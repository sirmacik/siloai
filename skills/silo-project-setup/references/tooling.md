# Choosing and placing the project's tools

## What the base image already has

Every siloai base carries node, uv, bun, the AWS CLI, gh, ripgrep, neovim, shellcheck and a pinned
`mise` (`MISE_DATA_DIR=/opt/mise`, global config in `/etc/mise`, `/opt/mise/shims` on `PATH`). Check
before adding anything:

```sh
SILOAI_DRYRUN=1 silo s -- -c 'command -v node && command -v uv && command -v mise'   # plan only
silo s -- -c 'command -v node && command -v uv && command -v mise && node --version && echo silo-ok'   # after the first silo build
```

Give each tool its own `command -v`: with several names, `command -v` succeeds when any one is found.

## Detect what the project needs

Read these, in this order, and write down each tool with the exact version the repository pins:

| Evidence | Tool and version source |
|---|---|
| `mise.toml`, `.mise.toml`, `.tool-versions` | every entry, as written |
| `.nvmrc`, `.node-version`, `package.json` `engines.node`, `packageManager` | node; pnpm/yarn version |
| `.python-version`, `pyproject.toml` `requires-python`, `uv.lock` | python (uv is already present) |
| `go.mod` `go`/`toolchain` line | go |
| `rust-toolchain.toml`, `rust-toolchain` | rust |
| `.ruby-version`, `Gemfile` `ruby` | ruby |
| `.terraform-version`, `required_version` in `*.tf` | terraform |
| `.java-version`, `pom.xml`, `build.gradle` | java (and maven/gradle) |
| `.github/workflows/*.yml` `setup-*` actions, `.gitlab-ci.yml` `image:` | versions CI uses; system packages CI installs |
| `Dockerfile`, `Containerfile`, `devcontainer.json` | system packages (`apt-get install …`) and tool versions only |
| `flake.nix`, `shell.nix`, `devbox.json` | the package list, translated to mise or distro packages |
| `Makefile`, `justfile`, README "Requirements" | tools called by the build/test commands |

When a version is only a range (`>=22`), pick the newest exact release in that range that mise
lists (`mise ls-remote <tool>` on the host if available) and say so in the report. Ask the user when
the evidence conflicts.

## Where each tool goes

From shared to specific; use the narrowest place that works.

1. **Already in the base**: nothing to do.
2. **`mise` (preferred for language runtimes and CLIs)**: one step per tool in `.silo/Containerfile`,
   after `RUN silo-install-pi`, as the `dev` user:

   ```dockerfile
   # Project tools, pinned to the repository's mise.toml
   RUN mise use -g node@22.12.0
   RUN mise use -g python@3.12.8
   ```

   Use the same exact versions as the repository's own pins so the baked tools and the repository
   config agree. The tools then run offline without shell activation.
3. **Python packages**: let the project's own `uv sync` install them in the workspace. Bake one into
   the image only when a CLI must be global, pinned (`RUN uv pip install …==<version>`, as the siloai
   docs describe), and confirm it in the marker launch.
4. **Distribution packages**: a root block using the package manager of `silo.yaml` `distro:`:

   ```dockerfile
   USER root
   # WHY: libpq headers for the psycopg build in tests
   RUN apt-get update && apt-get install -y --no-install-recommends libpq-dev && rm -rf /var/lib/apt/lists/*
   USER dev
   ```

   Fedora: `dnf -y install …`; Tumbleweed: `zypper --non-interactive install …`. Package names differ
   per distro. Always return to `USER dev`.
5. **A shared heavy stack** (TeX Live, a browser toolchain, a big SDK that several projects use):
   a `stacks.d/<name>.Containerfile`, and in `.silo/Containerfile`
   `ARG BASE_IMAGE=siloai-stack-<name>:latest` (or a last `FROM siloai-stack-<name>:latest`).

## `stacks.d` details

- Lookup order (first match wins): `~/.config/silo/stacks.d/`, then `SILOAI_STACKS_DIR` when set,
  otherwise the siloai superproject's `stacks.d/` and the siloai repository's `stacks.d/`. Put a new
  user stack in `~/.config/silo/stacks.d/` only with the user's consent (it is host config).
- Names match `[a-z0-9][a-z0-9_.-]*`. The image is `siloai-stack-<name>:latest`.
- A stack is built with an **empty context**: it must not `COPY` host files. It may `FROM` a base or
  another stack (chains up to 8, no cycles). It receives `SILO_DISTRO` (and `BASE_IMAGE` if declared).
- Its `FROM` gets the same distro and missing-image checks as a project base; use the package names of
  the stack's distro.
- `silo build --context-only` resolves and lists stacks (`stack: <image> <file>`) without building.
  `silo build` rebuilds a stack only when its file, parent or input images changed.

Minimal stack:

```dockerfile
ARG SILO_DISTRO=debian
FROM siloai-${SILO_DISTRO}:latest
USER root
RUN apt-get update && apt-get install -y --no-install-recommends texlive-latex-base && rm -rf /var/lib/apt/lists/*
USER dev
```

## Never

- Nix in the image, `nix*` keys in `silo.yaml`, or `silo nix` (adr-012).
- `COPY` from the repository or host paths (the context is `.silo/build/`, assembled by `silo build`).
- Secrets in `ARG`, `ENV`, `RUN` or a file: `silo build` strips key/token/secret/password-like
  environment variables and refuses credential-named files and token-shaped content, and you must not
  try to work around that. Logins happen inside the container after the build.
- Unpinned `latest` installers piped to a shell. If a tool has no mise backend or package, download a
  release at an exact version and verify its checksum in the step.
- Removing the template's `COPY bin/`, `COPY pi/` and `RUN silo-install-pi` lines.
