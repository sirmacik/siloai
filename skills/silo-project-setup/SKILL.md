---
name: silo-project-setup
description: >-
  Sets up a directory or Git repository to run coding agents under siloai's
  silo command — runs silo init, reads the generated .silo/silo.yaml and
  .silo/Containerfile, picks the project's tools (stacks.d stack, pinned mise
  step or Containerfile step, never Nix), chooses distro, variants and
  data_env grants safely, then runs silo build, silo home sync and a dry-run
  launch to verify. Use when the user says "set up silo in this directory",
  "sandbox this repo", "silo init", "build a silo image", "add a tool to the
  silo image" or "why does silo build fail". Do NOT use for building the
  siloai base images themselves, for running an agent in an existing tree,
  or for editing siloai's own source.
compatibility: "Requires the silo command (bash 4 or later), the matching silo-core binary, git, and podman or docker on the host"
license: Apache-2.0
metadata:
  version: "1.1.0"
---
# Set up silo for a project

`silo` runs coding agents in rootless containers. A **project tree** is a directory that holds
`.silo/` (owner config, never mounted) and `.silo-home/` (mounted as `/home/dev`). The workspace (the
Git repository) is mounted at its host path. Your job: create the tree, bake the project's tools into
its image, build it, and prove a launch works, using only the commands below.

You run on the **host**, not inside a silo. Never put tokens, keys or passwords in any file you write.

## Gotchas (read first)

- **`silo init` writes beside the repository, or registers in `~/.config/siloai/projects/<name>/`.**
  Inside Git, plain `silo init` uses the *parent* of the outermost Git work tree (a submodule resolves
  to its superproject): `cd parent/repo && silo init` creates `parent/.silo/` and `parent/.silo-home/`.
  When multiple repositories share a parent directory (e.g. `~/Projects/app`) and need separate images
  without wrapper directories, use `silo init --register <name>` to store config in
  `~/.config/siloai/projects/<name>/` and home in `~/.local/state/siloai/projects/<name>/home`.
  Tell the user the destination before you run it. `silo init` refuses a destination that contains the
  home directory or lies inside a private host directory such as `~/.config`, so a repository directly
  in `~` must move into a subdirectory or use `--register <name>`.
- **Outside Git, `silo init` uses `$PWD`, and a launch from that same directory is refused**
  (`workspace … contains … .silo`). Set `workspace: cwd` and launch from a subdirectory, or run
  `silo init ..` from the project directory so the tree is its parent. With the default
  `workspace: git-root` a non-Git directory fails with `set workspace: cwd`.
- **`silo init` refuses to overwrite** an existing `silo.yaml` (exit 2). Edit the file instead. For an
  old tree without `.silo/Containerfile`, `silo init --containerfile` adds only that file.
- **`SILOAI_DRYRUN=1` does not cover `silo build`.** `silo build` always builds. Use
  `silo build --context-only` for a dry check.
- **`silo x …` (isolated tier) ignores the project tree**: it runs the plain base image with no
  workspace. Use it only to check the base image; check the project image with `silo s -- -c '…'`.
- **The repository's build files do not reach the image.** `silo build` builds from `.silo/build/`,
  which it assembles from `.silo/Containerfile` and host helper files only. A `mise.toml`, `Dockerfile`
  or `flake.nix` in the repository is *input for you to translate*, never something to `COPY`.
- **No Nix in the image** (adr-012): `nix`, `nix_cache`, `nix_source`, `nix_inputs` keys in
  `silo.yaml` are errors, `silo nix` exits 2, and a workspace `flake.nix` is ignored.
- **`name:` sets the image tag** `silo-<name>:latest`; without it the tag comes from the tree
  directory's name (often an unhelpful `silo-parent`). Set it before the first build.
- **`distro:` defaults to `debian`** and must match a base image that exists on this host.
- **`.silo/` files must be yours and not group/world-writable**; the host `config.toml` that holds
  grants must not be group/world-writable either (`chmod go-w`).
- **The scaffolded `snapshot:` lists dotfiles that may not exist here.** Missing paths are reported
  as `missing` and skipped; that is not an error. Trim them to the user's real dotfiles.

## Checklist

1. Locate the tree (Step 1). State the destination to the user.
2. Check prerequisites and the base image (Step 2).
3. Run the init command chosen in Step 1, once; read `.silo/silo.yaml` and `.silo/Containerfile`; set `name:` and `distro:`.
4. Detect the project's tools and place each one (Step 4, [references/tooling.md](references/tooling.md)).
5. Pick variants and grants only if the user needs them ([references/policy.md](references/policy.md)).
6. `silo build --context-only`, then `silo home sync --dry-run`, `silo home sync`, `silo build`.
7. `SILOAI_DRYRUN=1 silo c`, then a marker launch `silo s -- -c '…'`.
8. Report back (last section).

## Step 1 — where the tree goes

```sh
git -C . rev-parse --show-toplevel 2>/dev/null || echo "not in Git"
git -C . rev-parse --show-superproject-working-tree   # non-empty: you are in a submodule
```

| Situation | Run | Tree | Workspace |
|---|---|---|---|
| Inside a Git repo needing its own image under a shared parent | `silo init --register <name>` | `~/.config/siloai/projects/<name>/` | the repo (`workspace: git-root`) |
| Inside a Git repo (or a subdirectory of it) | `silo init` | parent of the outermost work tree | the repo (`workspace: git-root`, the default) |
| Not in Git, project directory `proj/` | `silo init ..` from `proj/`, then `workspace: cwd` | parent of `proj/` | `proj/` (launch from `proj/`) |
| Not in Git, tree must be `proj/` itself | `silo init`, then `workspace: cwd` | `proj/` | the subdirectory you launch from |
| The user names a directory | `silo init DIR` | `DIR` | as above |

The full layout rules are in [references/layout-and-init.md](references/layout-and-init.md).

## Step 2 — prerequisites

```sh
bash --version | head -1          # 4 or later (macOS ships 3.2: brew install bash, first on PATH)
command -v silo && command -v git # one name per command -v
silo config                       # resolved config.toml path; read [defaults] layer, distro, container_runtime
silo images                       # existing registered project images and stacks.d stacks
```

The project image builds `FROM` the base of the installed layer: `siloai-<distro>:latest` (layer
`base`), `siloai-org-<org>-<distro>:latest` (layer `org`) or the private custom layer's image (layer
`custom`). Check that it exists with the configured runtime, for example
`podman image exists siloai-debian:latest`. If it is missing, **stop and tell the user** to build it
(`./build.sh --distro <d>`, or `org/build.sh` for an organisation); base builds take long and
are the user's call. On macOS also see the podman machine and Docker Desktop notes in
[references/troubleshooting.md](references/troubleshooting.md).

## Step 3 — `silo init` and what it wrote

Run the one init command that Step 1 selected (`silo init`, `silo init ..` or `silo init DIR`),
once, from the directory Step 1 names. Do not run a second, plain `silo init` afterwards: it would
create another tree in the wrong place, or stop because `silo.yaml` already exists.

It prints `created …` for `.silo/` (0700), `.silo/silo.yaml` (0600), `.silo/Containerfile` (0600) and
`.silo-home/` (0700). Read both files:

- `.silo/silo.yaml`: `version: 1`, commented `name:` and `build:`, `distro:` (set when the host
  config or `SILOAI_DISTRO` names one, otherwise commented), a `snapshot:` section
  (dotfiles copied into the home by `silo home sync`), an empty `variants:` with commented role presets
  `research`, `build`, `offline`. Uncomment `name:` and give a short lowercase name. Uncomment `distro:`
  if the host has only a non-Debian base. Unknown or duplicate keys are errors.
- `.silo/Containerfile`: `ARG SILO_DISTRO=debian`, `ARG BASE_IMAGE=…` (set by `silo init` from the
  layer), `FROM ${BASE_IMAGE}`, then a pi baseline step (`COPY bin/`, `COPY pi/`, `RUN silo-install-pi`,
  a no-op without pi settings). Keep those lines; add your steps after `RUN silo-install-pi`.
- After a build, `.silo/build/` (the context, with `build-info.json`) and, only when the host has pi
  settings, `.silo/pi-seed.json` appear. Do not edit them; `silo build` regenerates them.

## Step 4 — the project's tools

Read the repository's manifests, version files, CI files and any existing `Dockerfile`/`flake.nix`,
then put every tool in exactly one place, preferring the narrowest that fits:

| Need | Place | Example |
|---|---|---|
| A language runtime or CLI with a version | `.silo/Containerfile`: `RUN mise use -g <tool>@<exact version>` | `RUN mise use -g node@22.12.0` |
| A Python version | `RUN mise use -g python@<exact version>`; packages come from the project's `uv sync` | |
| Distribution packages | `.silo/Containerfile`: a `USER root` block with the distro's package manager, then `USER dev` | `apt-get` (debian), `dnf` (fedora), `zypper` (tumbleweed) |
| A heavy toolchain several projects share (TeX, Chromium) | a `stacks.d/<name>.Containerfile` stack and `ARG BASE_IMAGE=siloai-stack-<name>:latest` | built lazily by `silo build` |

Pin exact versions (copy them from the repository's own pins). Never `COPY` repository files, never
`ARG`/`ENV` a secret, never `curl | sh` an unpinned installer. Detection rules, the stack lookup order
and worked examples are in [references/tooling.md](references/tooling.md).

## Step 5 — policy (only what the user asked for)

Inside a tree every launch uses the `project` data profile: no host home, credentials or `SILOAI_ENV`
are mounted or forwarded. Do not change that. Variants can only tighten it; grants are host-side and by
name (`data_env`, `data_env_file` 0600 file, `data_keyring`, `data_gh`). Read
[references/policy.md](references/policy.md) before you add a variant, `home_mode`,
`data_env`/`data_gh`, `harden` or `network`.

## Step 6 — build

```sh
silo build --context-only     # dry check: resolves FROM, stacks ("stack: …" lines) and writes .silo/build/
silo home sync --dry-run      # what the home would receive; "missing" lines are fine
silo home sync
silo build                    # the real build: silo-<name>:latest
```

`--context-only` prints `context: …` and `image: silo-<name>:latest (not built: --context-only)`. A
`missing ~/… (not in the image)` line means an optional host helper is absent; it is not an error.
`silo build --no-cache` refetches packages. If a step fails, fix that step and build again.

## Step 7 — verify

```sh
SILOAI_DRYRUN=1 silo c                       # plan only: tree=, workspace=, image=, variant=, grants=
SILOAI_DRYRUN=1 silo @research c             # the same for each variant you defined
silo s -- -c 'node --version && echo silo-ok'   # marker launch: chain every tool you added with &&, marker last
SILOAI_DRYRUN=1 silo x shell -- -c 'echo ok' # optional: the isolated base image, no project tree
```

Check in the dry run that `tree=` is the tree from Step 1, `workspace=` the repository, `image=`
`silo-<name>:latest`, and `grants env=…` lists only names you meant. In the marker launch chain every
tool check with `&&` and print the marker last (for example
`silo s -- -c 'node --version && go version && echo silo-ok'`), so a failed check stops before the
marker; never separate the checks with `;`. It must exit 0 and print each version and then `silo-ok`. Do not start an interactive agent yourself; the user logs in inside
the container once via `silo auth login` (or copies non-rotating credentials with `silo auth clone --safe`).

## Report back

Tell the user, briefly:

- the tree path, the workspace, and the image tag (`silo-<name>:latest`) with its distro and base;
- each tool you added and where (`mise`, root block, stack) with its version and the file it came from;
- variants and grants you configured, and the dry-run `grants` line;
- the verification output (marker line, versions), and every command that failed with its exit code;
- what is left for them: logins inside the container, trimming `snapshot:` paths, anything you were
  unsure about. Do not commit or push unless asked.

Installing this skill for an agent: [references/install.md](references/install.md).

## Finalization

Classification: `terminal`
