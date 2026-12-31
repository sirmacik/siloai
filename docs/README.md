# Documentation

| Document | Contents |
|---|---|
| [Getting Started](getting-started.md) | Prerequisites, first image build, wrapper installation, first launch, aliases, and primary workflows (daily silo, CI sandbox, print mode, and agent matrix). |
| [The `silo` Command](silo.md) | Full CLI launch grammar, environment tokens, agent table, project/auth/browser/snapshot subcommands, persistent sessions, wrappers, precedence, and exit codes. |
| [Configuration](configuration.md) | `config.toml`, `SILOAI_*` environment variables, `silo.yaml` v1, variants, registered projects, `data_env_file` and `data_keyring`, `silo auth`, snapshots, and browser sidecar. |
| [Project Homes Runbook](project-homes-runbook.md) | Step-by-step guide for setting up in-tree and registered projects, agent logins, workspace snapshots, browser sidecar, refreshes, and resets. |
| [Security and Tiers](security-and-tiers.md) | Threat model, normal vs. isolated tiers, data profiles, runtime hardening, constrained networking, trusted inputs, workspace snapshots, and safe diagnostics. |
| [Building Images](building-images.md) | Rootfs architecture, multistage layout, `build.sh`, Podman vs. Docker BuildKit, `stacks.d/` shared stacks, organisation layers, custom layers, rollback points, and `upgrade-all`. |
| [VMs and Artifacts](vms-and-artifacts.md) | Exporting rootfs tarballs, QCOW2 disks, self-booting and layered EROFS VM artifacts, the `silo-vm.sh` runner, virtiofs/9p shares, and guest boot traces. |
| [macOS](macos.md) | Apple Silicon setup with Docker Desktop or podman machine, pack verification, troubleshooting, and Mac acceptance checklists. |
| [Docker and Apple Container](docker-and-apple-container.md) | Runtime selection, Docker Engine and Docker Desktop specifics, podman machine remote checks, cross-arch image transport, and why Apple `container` is not supported yet. |
| [Testing](testing.md) | Test phases (`test/test.sh`), hermetic workload security matrix, shellcheck baseline gate, image secret scan allowlist review, and periodic verification checks. |

Start with the project [README](../README.md) for an overview and quick start. For letting an AI coding agent scaffold a project tree, see the portable [silo-project-setup skill](../skills/silo-project-setup/SKILL.md).
