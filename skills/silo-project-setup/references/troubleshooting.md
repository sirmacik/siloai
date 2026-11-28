# Troubleshooting

Each row is a message silo prints and what to do. Stop and report to the user when the fix is a
host-wide change (building base images, editing runtime configuration, installing software).

| Message (or symptom) | Cause | Fix |
|---|---|---|
| `base image <image> is not built (build it with …)` | the base of the layer and `distro:` does not exist in this runtime | tell the user to run the command the message names (for the public base: `./build.sh --distro <d>`); then `silo build` |
| `stage image … is not built` | an old `.silo/Containerfile` with a builder stage | build the base again, or compare with the template (below) |
| `project image … is not built; run: silo build (from <tree> or below)` | the tree's image (shared by every directory below the `.silo` tree the message names) was never built | `silo build`; in a terminal the launch offers `Build it now? [Y/n]` (`SILOAI_NO_BUILD_PROMPT=1` disables it) |
| `… was built on <d>, but silo.yaml selects distro: <d>; run: silo build` | the project image's `io.siloai.distro` label differs from `distro:` | `silo build` |
| `predates silo.yaml distro:` | an image built before the `distro:` key | `silo build` |
| `the built image runs <d> (/etc/os-release), but silo.yaml selects distro: <d>` | the `FROM` chain ends on another distro | fix `BASE_IMAGE`/the stack's `FROM`, or `distro:` |
| a `FROM` naming another distro's siloai image is refused | `distro:` and the Containerfile disagree | make them agree |
| `run: silo build` on launch | the project image is not built yet | `silo build` |
| `stack cycle: a -> b -> a` / chain deeper than 8 | stacks `FROM` each other | break the cycle |
| `workspace: git-root, but … is not inside a Git repository (set workspace: cwd)` | no Git | `workspace: cwd`, see layout-and-init.md |
| `workspace … contains … .silo; it must not be mounted writable` | launched from the tree root with `workspace: cwd` | launch from the project subdirectory |
| `… already exists; edit it instead` | `silo init` on an existing tree | edit `.silo/silo.yaml`; `silo init --containerfile` only adds a missing Containerfile |
| `… contains the host home; choose a project directory` | init target is `~` or above | move the repository into a subdirectory |
| `nix: in-container Nix devShells were removed (adr-012)` | `nix*` key in `silo.yaml` | delete it, move the tools to `.silo/Containerfile` |
| `unknown variant '<v>' (defined in silo.yaml: …)` | typo or missing variant | use a listed name |
| `policy file … must be owned by caller and not group/world writable` | host `config.toml` permissions | `chmod go-w` on that file (ask first) |
| `runtime hardening is unavailable on this adapter` | `harden: true` on macOS or without rootless podman/cgroup v2 | drop the hardened variant on this host |
| `declare: -A: invalid option`, or a Bash version message | `silo` ran under bash 3.2 (macOS) | `brew install bash`, put it first on `PATH` |
| `silo: command not found` | `~/.local/bin` not on `PATH` | add it, or run the user's `silo` by full path |
| `siloai: podman remote: the machine adds to every container: …` | podman machine `containers.conf` sets `env_host = true` or `mounts`, or `mounts.conf` names an existing path | the user removes that entry in the machine (`podman machine ssh`) |
| `siloai: podman remote: cannot read the podman machine's containers.conf/mounts.conf` | `podman machine ssh` failed (machine stopped, or a non-machine `CONTAINER_HOST`) | `podman machine start`; or the user verifies the config by hand and sets `SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1` |
| an image exists under Docker but not under podman (or the reverse) | the runtimes keep separate stores | build in the runtime you launch with (`SILOAI_RUNTIME`) |
| `the Docker builder … uses the 'docker-container' driver` | a buildx builder that does not load images | `SILOAI_DOCKER_BUILDER=desktop-linux` (Docker Desktop) |
| `the Apple 'container' runtime is not supported yet` | `SILOAI_RUNTIME=container` | use `docker` or `podman` |

## macOS

- Docker Desktop is the default runtime; podman machine is the alternative
  (`podman machine init && podman machine start`). The tree must be below a directory the machine
  mounts, normally the home directory.
- `harden: true`, `network: none`, `network: gateway` and `silo vm` are refused on the Mac.
- `silo build` and launches with podman on macOS check the machine's configuration through
  `podman machine ssh` (the remote policy check above).

## Template drift

`silo build` always builds the tree's own `.silo/Containerfile`. After a siloai update, compare it
with the shipped template `templates/project/Containerfile` of the siloai checkout and carry the
changes over by hand, keeping the project's own steps; then `silo build`.

## Useful probes

```sh
SILOAI_DEBUG=1 SILOAI_DRYRUN=1 silo c      # one-line trace of runtime, tier, agent and target
silo build --context-only                  # FROM, stacks and context without building
ls -l ../.silo/build/build-info.json       # every context file with its SHA-256
silo home sync --dry-run -v                # unchanged files too
```
