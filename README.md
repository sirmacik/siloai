# SiloAI VM Orchestration Framework

![Architecture Diagram](docs/img/architecture_overview.svg)

## Overview
SiloAI VM Orchestration Framework provides a reproducible, cross-platform way to spin-up disposable QEMU VMs for multi-agent experimentation and CI.  
The repository is organised for clarity and future wave-1 expansion (see tickets).  

```
repo-root
├── scripts/        # shell helpers for VM lifecycle
├── config/         # YAML/JSON defaults
├── cloud_init/     # seed data for images
├── agent_api/      # thin wrappers around model CLIs
├── tools/          # small Go/Python utilities
├── docs/           # user & dev documentation
├── examples/       # hello-world and advanced flows
└── tests/          # pytest & bats test-suites
```

## Quick Start

```bash
# Linux/macOS prereqs
brew install qemu python@3.11 make         # macOS
sudo apt-get install qemu-system make git  # Debian/Ubuntu

# clone & bootstrap
git clone https://github.com/your-org/siloai.git
cd siloai
make help             # list available targets
make init             # download base images & verify checksums
make run-vm name=hello # launch sample VM
```

## Prerequisites
| Platform | Packages                                          |
|----------|---------------------------------------------------|
| macOS    | Homebrew, `qemu`, `python@3.11`, `gnu-getopt`, `make` |
| Linux    | `qemu-kvm`/`qemu-system`, `libvirt` (optional), `make`, `python3` |

For GPU passthrough or networking features read [`docs/setup.md`](docs/setup.md).

## Architecture (high-level)
The bootstrap script creates a *base image* then layers cloud-init seeds to spawn:

1. **Orchestrator VM** – runs Python orchestrator.
2. **Coder VMs** – run open-source LLM agents (Aider, Claude-Forge).
3. **CI VM** – executes integration tests.

Inter-VM comms use virtiofs + SSH; metrics exported to Prometheus (**T023**).

## Contributing
Please follow the ticket workflow. All commits MUST pass `make lint test`.

## License
This project is licensed under the MIT License – see [`LICENSE`](LICENSE).