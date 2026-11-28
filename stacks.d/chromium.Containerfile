# WARN: `silo build` uses an empty context (no COPY) and Debian package names (projects need `distro: debian`).
FROM siloai-debian:latest

USER root
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    set -eu; export DEBIAN_FRONTEND=noninteractive; \
    rm -f /etc/apt/apt.conf.d/docker-clean; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      chromium fontconfig fonts-dejavu-core fonts-liberation fonts-noto-core fonts-noto-color-emoji; \
    fc-cache -f >/dev/null
# WHY: Chromium writes an NSS database (pki/nssdb) and crash dirs under HOME/XDG dirs; in the mounted project
# home siloai's trusted-inputs check reads that as a private browser profile and refuses every later launch.
# The wrapper shadows /usr/bin/chromium on PATH and keeps that state in the container's own /tmp.
RUN printf '%s\n' '#!/bin/sh' \
      'state="$(mktemp -d /tmp/chromium-home.XXXXXX)" || { echo "chromium: mktemp failed" >&2; exit 1; }' \
      'HOME="$state" XDG_CONFIG_HOME="$state/.config" XDG_DATA_HOME="$state/.local/share" XDG_CACHE_HOME="$state/.cache"' \
      'export HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME' \
      'exec /usr/bin/chromium "$@"' > /usr/local/bin/chromium \
 && chmod 755 /usr/local/bin/chromium \
 && [ "$(command -v chromium)" = /usr/local/bin/chromium ] \
 && chromium --version
USER dev
