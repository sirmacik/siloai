# Shipped stacks

`silo build` builds `siloai-stack-<name>:latest` from `<name>.Containerfile` when a project's `.silo/Containerfile` builds `FROM` it (adr-012). The files here ship in every pack, so they build only `FROM` public images (`siloai-<distro>:latest` or another public stack). See [shared stacks](../docs/building-images.md#shared-stacks--stacksdnamecontainerfile) for the lookup order and freshness rules.

| Stack | Base | Contents |
|-------|------|----------|
| `chromium` | `siloai-debian:latest` | Chromium, fonts, and a `chromium` wrapper that keeps browser state in `/tmp` |

To use one, set the base in the project's `.silo/Containerfile` and run `silo build`:

```dockerfile
ARG SILO_DISTRO=debian
ARG BASE_IMAGE=siloai-stack-chromium:latest
FROM ${BASE_IMAGE}
```

To add your own stack, put `<name>.Containerfile` in `~/.config/silo/stacks.d/`. A file there overrides a shipped stack of the same name. A stack is built with an empty context, so it must not `COPY` host files.
