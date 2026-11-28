#!/usr/bin/env bash
set -euo pipefail
case "${DISTRO:?DISTRO is required}" in
  debian)
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends shellcheck tree ;;
  fedora)
    dnf -y install --setopt=install_weak_deps=False ShellCheck tree
    dnf clean all ;;
  tumbleweed)
    zypper --non-interactive refresh
    zypper --non-interactive install --no-recommends ShellCheck tree
    zypper clean --all ;;
  *) echo "60-example-tools: unsupported DISTRO '$DISTRO'" >&2; exit 1 ;;
esac
# WHY: the image must not ship without a tool the layer promises on every distro.
for c in shellcheck tree; do
  command -v "$c" >/dev/null || { echo "60-example-tools: $c missing on $DISTRO" >&2; exit 1; }
done
