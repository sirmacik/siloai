#!/usr/bin/env bash
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
mkdir "$scratch/home" "$scratch/bin"
for command_name in gh podman; do
  printf '#!/bin/sh\nexit 1\n' > "$scratch/bin/$command_name"
  chmod +x "$scratch/bin/$command_name"
done
cd "$REPO"
env -i HOME="$scratch/home" PATH="$scratch/bin:/usr/bin:/bin:/run/current-system/sw/bin" SILOAI_RUNTIME=podman \
  bash -c '. test/lib.sh; . test/30-runner.sh; t_summary'
