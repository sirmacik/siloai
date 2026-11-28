# Example custom layer

A small, public custom layer to copy and adapt. It builds `siloai-custom-<distro>:latest` on top of a `siloai-<distro>` base, with the same build contract that silo expects from any custom layer:

- one `Containerfile.custom` for every distro: `build.sh --distro <d>` passes `--build-arg DISTRO=<d>` and the file builds `FROM siloai-<d>-tools:latest`, the base's tools stage;
- the core agents (claude, codex, agy) are the stage images the base build tagged, at the versions the base's `io.siloai.agent.<agent>.version` labels name, and each stage tag must hold the image the base's `io.siloai.stage.<stage>` label records;
- the image carries the label `io.siloai.distro=<d>`;
- the image is built under a temporary tag, and `siloai-custom-<d>:latest` moves only after the image's `io.siloai.distro` label and `/etc/os-release` ID match `--distro`. A refused image leaves the published tag unchanged.

It adds one tool step (`shellcheck` and `tree`, under each distro's package names) and one agent ([pi](https://www.npmjs.com/package/@earendil-works/pi-coding-agent), in its own stage at an exact version). Replace both with your own.

| Path | What it is |
|------|------------|
| `build.sh` | The entry point. Checks the base, passes the build arguments, verifies the image, then moves the tag. |
| `Containerfile.custom` | The stages: the core agent sources, `agent-pi`, `custom-tools` and the final image. |
| `lib/60-example-tools.sh` | The tool step: distro packages, then a check that each promised command exists. |
| `lib/70-example-agent.sh` | The agent step: one npm package at one version into `/opt/npm-global`. |
| `wrappers/install.sh` | Installs the silo aliases (`sc`, `silo-claude`, ...) pinned to the custom layer. |

## Build and use

Build the base of the distro first, then the layer. From a siloai checkout:

```bash
src/siloai/build.sh --distro debian
src/siloai/examples/siloai-custom-example/build.sh --distro debian --agent-version pi=1.10.0
```

Without `--agent-version`, pi resolves to its newest release, which needs the network. `--distro fedora` and `--distro tumbleweed` work the same way; without `--distro` the script builds Debian, whatever distro your configuration selects, so build every distro you run. `build.sh` refuses `--build-arg DISTRO=…`, a passthrough `--build-arg` for a core agent image or version, flags that would swap a checked input (`-f` in any form, `--file`, `--from`, `--build-context`, `--pull`) and passthrough output names (`-t`, `--tag`, `--output`, `--push`, `--target`, `--iidfile` and the like): only the script names the image. With podman it builds with `--pull=never`, and after the build it checks that every stage tag still holds the image ID the build was labelled with, so a base rebuilt meanwhile leaves the published tag unchanged.

Select the layer in `~/.config/siloai/config.toml`:

```toml
[defaults]
layer = "custom"
```

A bare `silo claude` then runs `siloai-custom-<distro>:latest` for the configured distro. `SILOAI_LAYER=custom` does the same for one command. A project's `silo build` already builds `FROM siloai-custom-<distro>:latest`, where the distro is `silo.yaml` `distro:`, so build the layer for that distro first. To get aliases that always use the layer:

```bash
src/siloai/examples/siloai-custom-example/wrappers/install.sh --prefix ~/.local/bin
```

## Fork and adapt

1. Copy this directory into a repository of your own, next to a siloai base checkout:

   ```bash
   cp -r siloai/src/siloai/examples/siloai-custom-example my-layer
   cd my-layer && git init && git add . && git commit -m "custom layer from the siloai example"
   ```

   `build.sh` and `wrappers/install.sh` look for the base in `SILOAI_BASE_REPO`, then two directories up (the example in place), then in `../siloai/src/siloai` (a siloai superproject beside your copy, as above), then in `../siloai` (a clone of the base itself). Set `SILOAI_BASE_REPO=/path/to/siloai/src/siloai` when your copy sits anywhere else; `./build.sh` and `wrappers/install.sh` then run from `my-layer` as shown in the next steps. Commit `Containerfile.custom`: `build.sh` takes the layer timestamp from its commit time, so an unchanged layer keeps its digest (`SILOAI_BUILD_EPOCH` overrides it).

2. **Add a tool.** Add the package to each distro branch of `lib/60-example-tools.sh` (the names often differ: `shellcheck` on Debian is `ShellCheck` on Fedora and Tumbleweed) and the command to the check loop at its end. For a tool that is not packaged, download it in another `lib/` script with the base's `dl_verify` helper (`. /opt/siloai/lib/common.sh`), which checks a sha256, and `COPY` and `RUN` that script in the `custom-tools` stage. Scripts for the image's `PATH` can go in a `bin/` directory with `COPY bin/ /opt/siloai/bin/`.

3. **Add an agent.** Copy the `agent-pi` stage, rename it, and change the package and the version argument; then copy its output into the final stage with `COPY --from=agent-<name> --chown=dev:dev /opt/npm-global/ /opt/npm-global/` and add an `io.siloai.agent.<name>.version` label. In `build.sh`, add the name to `EXTRA_AGENTS` (lower-case letters, digits and `_` only: it becomes the `<NAME>_VERSION` build argument) and pass its version (`--agent-version <name>=<version>` or `--build-arg <NAME>_VERSION=<version>`; the automatic lookup in `lib/resolve-agent-versions.sh` only knows the agents siloai ships). `silo <agent>` launches only the agents in the base's registry (`lib/agents.sh`); start any other agent from `silo shell`.

4. **Add a wrapper.** `wrappers/install.sh` forwards to the base generator with `--layer custom`, so every alias it writes exports `SILOAI_LAYER=custom`. For an alias of your own, write a script that exports the variables it needs and calls silo, for example:

   ```bash
   #!/usr/bin/env bash
   export SILOAI_LAYER=custom SILOAI_DISTRO=fedora
   exec silo claude -- "$@"
   ```

5. Keep secrets out of the layer. Credentials reach containers at run time by name (`-e VAR`) and never belong in a `COPY`, a `--build-arg` or a script in this directory; anything in the image can be read by every agent that runs in it.

The checks of this example run offline with a fake runtime: `bash src/siloai/test/58-custom-example.sh`.
