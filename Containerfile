# siloai — base image for every distro (ticket-132): DISTRO=debian (debian:trixie-slim + trixie-backports),
# fedora (fedora:latest) or tumbleweed (openSUSE Tumbleweed). Only the os stage differs per distro, in
# lib/10-os.sh; the tools stage and the final image are the same for all three.
# Multistage (ticket-127): os -> tools -> the final image, which only copies each agent in from the
# distro-neutral stage images of Containerfile.agents. A new agent version changes one COPY layer; a
# weekly DISTRO_REFRESH rebuilds os and tools. build.sh passes DISTRO, the matching OS_BASE, the agent
# images and exact agent versions, and tags siloai-<distro>-tools; see docs/building-images.md.
# WARN: Docker BuildKit must build this file too. Reference other images only through a global ARG in
# a FROM line (FROM ${IMAGE} AS alias); BuildKit rejects variables in COPY --from.
ARG DISTRO=debian
ARG OS_BASE=docker.io/library/debian:trixie-slim
ARG CLAUDE_IMAGE=siloai-agent-claude:latest
ARG CODEX_IMAGE=siloai-agent-codex:latest
ARG AGY_IMAGE=siloai-agent-agy:latest
FROM ${CLAUDE_IMAGE} AS claude-src
FROM ${CODEX_IMAGE} AS codex-src
FROM ${AGY_IMAGE} AS agy-src

# --- os: distro packages + upgrade, dev user. DISTRO_REFRESH (an ISO week) is the only weekly bust. ----
FROM ${OS_BASE} AS os

# WHY: ci/rebuild-images.sh removes an image it recorded as built only while it carries this label. Any
# image FROM this one inherits it, so the label alone never marks an image as the job's.
LABEL io.siloai.managed="true"

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8

COPY lib/10-os.sh /build-os/10-os.sh
# WHY: a cached RUN is matched on its text alone, so without DISTRO_REFRESH in it and the upgrade, a
# rebuild never installs security fixes for packages that came with the base image (ticket-126, A1).
# Package caches stay on cache mounts (packages and lists are NOT committed); each distro uses its own.
ARG DISTRO
ARG DISTRO_REFRESH=0
ARG OS_BASE
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    --mount=type=cache,target=/var/cache/libdnf5,sharing=locked \
    --mount=type=cache,target=/var/cache/zypp,sharing=locked \
    set -eux; \
    echo "distro refresh: ${DISTRO_REFRESH}"; \
    bash /build-os/10-os.sh "${DISTRO}"; \
    rm -rf /build-os

RUN set -eux; \
    groupadd -g 1000 dev; \
    useradd -m -u 1000 -g dev -s /bin/bash dev; \
    printf 'dev ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/dev; chmod 0440 /etc/sudoers.d/dev; \
    mkdir -p /opt/npm-global /opt/siloai/lib; \
    chown -R dev:dev /opt/npm-global

ENV NPM_CONFIG_UPDATE_NOTIFIER=false NPM_CONFIG_FUND=false \
    NPM_CONFIG_PREFIX=/opt/npm-global \
    PATH=/opt/npm-global/bin:/opt/siloai/bin:/opt/mise/shims:/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin

# WHY: podman 5.4 reuses a cached `LABEL k=${ARG}` step when only the arg's value changed (measured), so
# these labels follow the RUN steps above, whose cache keys hold DISTRO_REFRESH and OS_BASE. The rebuild
# job reads both in critical:<agent> mode to rebuild with the same refresh and the exact OS input.
LABEL io.siloai.distro-refresh="${DISTRO_REFRESH}" \
      io.siloai.os-base="${OS_BASE}"

# --- tools: per-tool layers (stable -> volatile), then the shared lib and finalize. ------------------
# The private custom image builds FROM this stage (tag siloai-<distro>-tools), not FROM the final image.
FROM os AS tools
WORKDIR /build
COPY lib/common.sh ./common.sh

# WHY (ticket-137): uv, mise and bun are pinned by sha256 and cached by hash on /opt/dl (lib/common.sh dl_cached).
COPY lib/20-uv.sh ./
RUN --mount=type=cache,target=/opt/dl bash 20-uv.sh

# WHY (adr-012): mise replaces in-container Nix devShells; shims under /opt/mise run without activation.
# WHY (ticket-147): the image tests read this label, not the Nix artifacts themselves, to tell an image built
# after the removal from a stale one; every layer built FROM tools inherits it.
LABEL io.siloai.no-nix="adr-012"
COPY lib/25-mise.sh ./
RUN --mount=type=cache,target=/opt/dl bash 25-mise.sh
ENV MISE_DATA_DIR=/opt/mise \
    MISE_CONFIG_DIR=/etc/mise

COPY lib/30-bun.sh ./
RUN --mount=type=cache,target=/opt/dl bash 30-bun.sh

COPY lib/40-awscli.sh ./
RUN bash 40-awscli.sh

# baked portable scripts (pbcopy/pbpaste shims) onto /opt/siloai/bin
COPY rootfs/ /

# vibe stays in tools (user decision 2026-11-27): uv-managed Python is not tested across distros.
COPY lib/80-uv-tools.sh ./
RUN --mount=type=cache,target=/root/.cache/uv bash 80-uv-tools.sh

# WHY: the stable --timestamp gives every committed file one mtime, which makes default .pyc files stale on
# every start (ticket-127 .pyc test); rewrite them as checked-hash after the last Python install.
COPY lib/90-pyc-hash.sh ./
RUN bash 90-pyc-hash.sh

COPY lib/ /opt/siloai/lib/
# WHY: /etc/profile resets PATH, so login shells get the siloai PATH from profile.d. The dev-owned XDG
# dirs exist up front because a bind mount under .local/share creates missing parents as root (EACCES
# for agents that mkdir their own state dir).
RUN set -eux; chmod +x /opt/siloai/lib/*.sh; \
    ln -sf /opt/siloai/lib/upgrade-all.sh /usr/local/bin/upgrade-all; \
    printf 'export PATH=/opt/npm-global/bin:/opt/siloai/bin:/opt/mise/shims:/usr/local/bin:$PATH MISE_DATA_DIR=/opt/mise MISE_CONFIG_DIR=/etc/mise\n' > /etc/profile.d/siloai.sh; \
    mkdir -p /home/dev/.local/share /home/dev/.local/state /home/dev/.local/bin \
             /home/dev/.config /home/dev/.cache; \
    chown -R dev:dev /home/dev; \
    rm -rf /build

# WHY: no AGENT_SKILLS_PATH: agents read skills from their own generated dirs (e.g. ~/.claude/skills,
# real files mounted by run.sh); ~/.rulesync is the stow source and is not mounted (t10). TMUX_TMPDIR:
# openSUSE's tmux expects a runtime directory a minimal container lacks (t59); /tmp is tmux's own default
# elsewhere. SSL_CERT_FILE: lib/10-os.sh links the distro's bundle to one path.
ENV EDITOR=nvim \
    VISUAL=nvim \
    SSL_CERT_FILE=/etc/ssl/siloai-ca-bundle.crt \
    TMUX_TMPDIR=/tmp \
    UV_TOOL_DIR=/opt/uv/tools

WORKDIR /home/dev
USER dev
CMD ["bash"]

# --- final: tools + each agent, one COPY layer per agent (no chown -R in a later layer) -------------
FROM tools AS siloai
COPY --from=claude-src --chown=dev:dev /opt/npm-global/ /opt/npm-global/
COPY --from=codex-src --chown=dev:dev /opt/npm-global/ /opt/npm-global/
COPY --from=agy-src /out/agy /usr/local/bin/agy
ARG DISTRO
ARG CLAUDE_VERSION=latest
ARG CODEX_VERSION=latest
ARG AGY_VERSION=latest
# WHY: org/build.sh and silo build read io.siloai.distro to refuse a layer on another distro.
LABEL io.siloai.distro="${DISTRO}" \
      io.siloai.agent.claude.version="${CLAUDE_VERSION}" \
      io.siloai.agent.codex.version="${CODEX_VERSION}" \
      io.siloai.agent.agy.version="${AGY_VERSION}"
