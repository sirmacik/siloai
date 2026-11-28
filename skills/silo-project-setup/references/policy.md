# Distro, tier, data profile, variants and grants

Change policy only when the user asks for it. The defaults are the safe ones.

## Distro

`silo.yaml` `distro:` is `debian` (default), `fedora` or `tumbleweed`. `silo build` passes it as
`SILO_DISTRO`, refuses a `FROM` that names a siloai image of another distro, refuses a base whose
`io.siloai.distro` label differs, and after the build checks `/etc/os-release` before it moves the tag.
Pick the distro whose base image exists on this host (Step 2 of `SKILL.md`); package names in root
blocks and stacks must match it. After changing `distro:`, run `silo build` again.

## Tier

| Token | Tier | Uses the project tree? |
|---|---|---|
| none (`c`, `container`) | normal | yes: project image, `.silo-home`, workspace |
| `x` / `iso` | isolated | **no**: plain base image, no workspace, no grants |
| `vm` | VM | refused in project mode |

`p` / `print` runs the agent's one-shot command (`silo p c -- "prompt"`); it is not a tier.

## Data profile

Inside a tree every launch uses the **`project`** profile automatically: the home is `.silo-home/`,
no host home or credential directories are mounted, `SILOAI_ENV` and the legacy provider allowlist are
not forwarded, the host gh token is not read, and `[podman].args` from the host config are ignored.
Outside a tree the default is `scoped`; `legacy` is deprecated. Do not set `SILOAI_DATA_PROFILE` for a
project; a forced `legacy` or `scoped` turns project mode off and refuses variants.

## Grants (`data_env`, `data_gh`)

Grants are explicit, by **name**, and live in the host's `config.toml`, never in the repository:

```toml
[defaults]
data_env = "ANTHROPIC_API_KEY"   # names only; the value stays in the launching shell
# data_gh = true                 # a token from the host gh helper
```

- The container gets `-e NAME` only, so values never appear in argv or in files silo writes. The
  workload can read them, so grant only what the agent needs. The variable must be set in the shell
  that launches `silo`; a dry run lists the granted name even when it is unset, so it does not prove
  the value is there.
- Reserved names (`HOME`, `XDG_*`, `LLM_USER_PATH`, loader/shell injection variables, `SILOAI_*`) are
  rejected.
- The `config.toml` must be owned by the user and not group/world-writable.
- Editing the user's `config.toml` is a host change: ask first, and never write a value into it.

`SILOAI_DRYRUN=1 silo c` prints `grants env=<names> gh=<bool> withheld=<names>`.

## Variants

Variants live under `variants:` in `silo.yaml` and are selected with `silo @<name> <agent>` or
`SILOAI_VARIANT=<name>`; `default_variant` applies when none is selected and `@default` forces the
project default. A variant can only **tighten** the project default; it cannot add mounts, credential
directories, runtime arguments or grants.

The scaffold's commented presets:

```yaml
variants:
  research:          # no host credentials reach the agent
    data_gh: false
    data_env: []
  build:             # the host's grants, optionally narrowed to these names
    data_env: [ANTHROPIC_API_KEY]
  offline:           # no network and no grants; needs rootless podman (cgroup v2) or rootless docker
    harden: true
    network: none
    data_gh: false
    data_env: []
```

Other variant keys: `image` (by reference only), `home: shared|per-agent|isolated|none`, `snapshot`,
`browser: false`, `workspace: live|snapshot` with `workspace_exclude`. Notes:

- `network: none` cuts the model APIs too; an agent there cannot reach its provider. Use it for
  offline test runs or print-mode jobs with local tools only. `none` and `gateway` need `harden: true`.
- `harden: true` is refused on macOS and under enforcing SELinux.
- `home: none` is a tmpfs home: nothing persists and every login is lost.
- `workspace: snapshot` runs against a private copy; review it with `silo snapshot review <run>`.
- Variant names match `[a-z0-9][a-z0-9-]{0,31}`; `default` and `agent-*` are reserved.

Check every variant with a dry run; it prints the effective policy, for example
`variant=offline home_mode=shared harden=true network=none …`, and fails exactly where a real launch
would (an unknown variant lists the defined ones).
