#!/usr/bin/env bash
# 10-os.sh <debian|fedora|tumbleweed> — the os stage of Containerfile: distro packages, the gh and Node
# repositories, a full upgrade, the en_US.UTF-8 locale, pnpm, and the canonical CA bundle link
# /etc/ssl/siloai-ca-bundle.crt (SSL_CERT_FILE of every image). Runs as root inside the build only.
# The package lists map 1:1 where names differ (sqlite3->sqlite, openssh-client->openssh-clients,
# xz-utils->xz, locales->glibc-langpack-en/glibc-locale, build-essential->gcc/gcc-c++/make).
set -euxo pipefail
DISTRO="${1:?usage: 10-os.sh debian|fedora|tumbleweed}"
CA_LINK=/etc/ssl/siloai-ca-bundle.crt

os_id="$(. /etc/os-release && printf '%s' "$ID")"
case "$DISTRO:$os_id" in
  debian:debian|fedora:fedora|tumbleweed:opensuse-tumbleweed) ;;
  *) echo "10-os.sh: DISTRO=$DISTRO, but the OS_BASE image runs '$os_id' (build.sh passes the matching OS_BASE)" >&2; exit 1 ;;
esac

case "$DISTRO" in
  debian)
    export DEBIAN_FRONTEND=noninteractive
    rm -f /etc/apt/apt.conf.d/docker-clean
    printf 'Acquire::Retries "5";\nAcquire::http::Timeout "120";\nAcquire::https::Timeout "120";\n' > /etc/apt/apt.conf.d/80-siloai-retries
    printf 'APT::Keep-Downloaded-Packages "true";\n' > /etc/apt/apt.conf.d/keep-cache
    printf 'deb http://deb.debian.org/debian trixie-backports main\n' > /etc/apt/sources.list.d/backports.list
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl gnupg
    install -m0755 -d /etc/apt/keyrings
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
    chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main\n' "$(dpkg --print-architecture)" > /etc/apt/sources.list.d/github-cli.list
    # WHY: the NodeSource key and repository are pinned directly instead of piping setup_26.x to bash (t38/SEC-04).
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
    chmod go+r /etc/apt/keyrings/nodesource.gpg
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_26.x nodistro main\n' "$(dpkg --print-architecture)" > /etc/apt/sources.list.d/nodesource.list
    apt-get update
    apt-get install -y --no-install-recommends \
      build-essential coreutils file findutils gawk gh git gnupg \
      gzip jq less libffi-dev locales neovim nodejs openssh-client \
      poppler-utils python3 python3-dev python3-pip python3-venv ranger ripgrep sed \
      shellcheck sqlite3 sudo tar tmux unzip wget xz-utils pigz
    apt-get upgrade -y
    sed -i 's/^# *\(en_US.UTF-8 UTF-8\)/\1/' /etc/locale.gen; locale-gen
    # WHY: Node 26 no longer bundles corepack; fall back to npm and never fail the build on pnpm.
    { corepack enable && corepack prepare pnpm@latest --activate; } || npm install -g pnpm || true
    bundle=/etc/ssl/certs/ca-certificates.crt
    ;;
  fedora)
    # WHY: dnf5's defaults (timeout=30 s below minrate=1000 B/s) gave up on a 26 KiB/s link ("All mirrors
    # were tried", 2026-11-25); retry longer and abort only a transfer that really stalls.
    printf 'retries=20\ntimeout=120\nminrate=100\n' >> /etc/dnf/dnf.conf
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 https://cli.github.com/packages/rpm/gh-cli.repo -o /etc/yum.repos.d/gh-cli.repo
    dnf -y install \
      ca-certificates curl gnupg2 \
      gcc gcc-c++ make coreutils file findutils gawk gh git \
      gzip jq less libffi-devel glibc-langpack-en neovim nodejs npm openssh-clients \
      poppler-utils python3 python3-devel python3-pip ranger ripgrep sed \
      ShellCheck sqlite sudo tar tmux unzip wget xz pigz
    dnf -y upgrade --refresh
    dnf clean all
    # WHY: Fedora's nodejs does not bundle corepack; fall back to npm and never fail the build on pnpm.
    { corepack enable && corepack prepare pnpm@latest --activate; } || npm install -g pnpm || true
    # WHY: the extracted bundle is the one update-ca-trust maintains; Fedora 45 no longer ships the legacy
    # /etc/pki/tls/certs/ca-bundle.crt link, and a missing file makes curl fail (exit 77).
    bundle=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem
    ;;
  tumbleweed)
    # WHY: `zypper dup` is openSUSE's documented update path for Tumbleweed.
    zypper --non-interactive refresh
    zypper --non-interactive dup --no-recommends
    zypper --non-interactive install --no-recommends \
      ca-certificates curl gpg2 \
      gcc gcc-c++ make coreutils file findutils gawk gh git \
      gzip jq less libffi-devel glibc-locale neovim nodejs-default npm-default openssh-clients \
      poppler-tools python3 python3-devel python3-pip ranger ripgrep sed \
      ShellCheck sqlite3 sudo tar tmux unzip wget xz pigz
    zypper clean --all
    { corepack enable && corepack prepare pnpm@latest --activate; } || npm install -g pnpm || true
    bundle=/etc/ssl/ca-bundle.pem
    ;;
esac

[ -s "$bundle" ] || { echo "10-os.sh: CA bundle $bundle is missing on $DISTRO" >&2; exit 1; }
ln -sfn "$bundle" "$CA_LINK"
node --version; npm --version; shellcheck --version >/dev/null
