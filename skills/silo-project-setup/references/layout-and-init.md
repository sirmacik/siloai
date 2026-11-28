# Layout, `silo init` and `silo.yaml`

## The layout

```text
parent/
  .silo/          owner config: silo.yaml, Containerfile, build context (never mounted)
  .silo-home/     mounted as /home/dev in every container of the project
  repo/           the workspace, mounted at its host path
```

A launch from `repo/` or any directory below it walks up to the nearest `.silo/silo.yaml` and uses
that tree. The working directory in the container is always `$PWD`.

## Where `silo init` writes

`silo init [DIR]` without `DIR` uses the parent of the outermost Git work tree that contains `$PWD`
(from a submodule: the superproject's parent), or `$PWD` outside Git. It creates `.silo/` (0700),
`.silo/silo.yaml` (0600), `.silo/Containerfile` (0600) and `.silo-home/` (0700), and prints one
`created <path>` line per item.

It refuses (exit 2, nothing written):

- an existing `.silo/silo.yaml` (`… already exists; edit it instead`);
- a destination that contains the host home, or lies inside a private host directory (`~/.ssh`,
  `~/.config`, `~/.local`, `~/.aws`, agent state directories);
- a destination inside another tree's `.silo`, `.silo-home` or `.silo-homes`;
- `.silo/` or `.silo-home/` that is a symlink or writable by group/others.

`silo init --containerfile [DIR]` adds only `.silo/Containerfile` to an older tree; it also refuses to
overwrite.

Run interactively, `silo init` may offer to clone agent logins from another silo after a warning
about shared credentials. Decline unless the user asked for it; a fresh login per project is the safe
default.

## Workspace: `git-root` vs `cwd`

| `workspace:` | Mounted | Use when |
|---|---|---|
| `git-root` (default) | the outermost Git work tree containing `$PWD` | the project is a Git repository |
| `cwd` | `$PWD` only | the project is not in Git |

A launch is refused when the workspace equals, contains or is inside `.silo/` or `.silo-home/`, when it
contains the host home, or when it is inside a private host directory. So with `workspace: cwd` never
launch from the tree directory itself; launch from the project subdirectory.

Not in Git, the two working layouts are:

```sh
# A: the project directory becomes the workspace, its parent the tree
cd proj && silo init ..
# then add `workspace: cwd` to ../.silo/silo.yaml and launch from proj/

# B: the tree is the directory itself; launch from a subdirectory
cd proj && silo init
# then add `workspace: cwd` to .silo/silo.yaml and launch from proj/src (or another subdirectory)
```

## `silo.yaml` v1 keys

```yaml
version: 1                 # required, must be 1
name: demo                 # image tag silo-<name>:latest (default: tree directory name, folded to [a-z0-9._-])
image: …                   # optional; pins another image and skips silo-<name>:latest
home_mode: shared          # shared (default) | per-agent
inherit: true              # false: no ancestor .silo-home overlay
variants: {…}              # named image, home and sandbox settings (see policy.md)
default_variant: …         # variant used when none is selected
workspace: git-root        # git-root (default) | cwd
snapshot: {…}              # host dotfiles for silo home sync
browser: false             # true: Playwright/chrome-devtools sidecar (silo browser …)
distro: debian             # debian (default) | fedora | tumbleweed
auth_paths: […]            # extra home-relative files that login cloning may copy
```

Unknown keys, duplicate keys, other `version` values and malformed YAML are errors. Do not set
`image:` when you want `silo build` to manage the image: with `image:` absent and `.silo/Containerfile`
present, launches use `silo-<name>:latest` automatically.

## The `snapshot:` section

`silo home sync` copies selected host files into `.silo-home/` as regular files (Stow links are
resolved). Every file must resolve inside one of `snapshot.roots`; credential files (agent logins,
`keys.json`, `auth.json`, `hosts.yml`, …) are always refused even when listed. The scaffold lists a
typical maintainer setup; on another host most entries print `missing` and are skipped. Trim `roots`
and `paths` to directories the user really has, and keep `git_identity: true` only if the user wants
their Git name and email in the container.

## What `silo init` chose for the Containerfile

`ARG BASE_IMAGE=` in `.silo/Containerfile` comes from the layer (`SILOAI_LAYER` or `[defaults] layer`,
default `base`):

| Layer | `BASE_IMAGE` default |
|---|---|
| `base` | `siloai-${SILO_DISTRO}:latest` |
| `org` | `siloai-org-<org>-${SILO_DISTRO}:latest` (and a work-profile `snapshot:`) |
| `custom` | the private custom layer's `…-${SILO_DISTRO}:latest` image |

`SILO_DISTRO` comes from `silo.yaml` `distro:` at build time. If the user wants another layer, re-run
`silo init` in a fresh tree with `SILOAI_LAYER=<layer>` rather than hand-editing the image name.
