#!/usr/bin/env bash
# common.sh — shared helpers for siloai lib/ install scripts.
# Sourced both at build time (run as root in the image) and at runtime
# (host build.sh/run.sh, and in-image upgrade-all). Arch-aware, distro-agnostic:
# distro differences live in the Containerfiles, never here.
set -euo pipefail

# WHY (ticket-143): every host script needs Bash 4 or later (macOS: brew install bash, first on PATH); the
# Bash 3.2 constraint on the build entry points was dropped (user decision 2026-12-03).
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
  echo "siloai: bash >= 4 required (you have bash ${BASH_VERSION:-unknown}); on macOS: brew install bash and put it first on PATH" >&2
  return 1 2>/dev/null || exit 1
fi

# arch detection
# siloai_arch -> amd64 | arm64   (normalized)
siloai_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) echo "siloai: unsupported arch: $(uname -m)" >&2; return 1 ;;
  esac
}

# siloai_uname_m -> raw machine (x86_64 / aarch64) — some installers want this verbatim
siloai_uname_m() { uname -m; }

# small utilities
have() { command -v "$1" >/dev/null 2>&1; }
siloai_warn() { echo "[siloai][WARN] $*" >&2; }

_siloai_basename_var() {
  local __bn_b="$2"
  # WHY: match basename(1): `/` (and `//`) is "/", a trailing-slash path loses only the slashes.
  case "$__bn_b" in /*) [ "${__bn_b//\//}" != "" ] || { printf -v "$1" '%s' /; return 0; } ;; esac
  while [ "${#__bn_b}" -gt 1 ] && [ "${__bn_b%/}" != "$__bn_b" ]; do __bn_b="${__bn_b%/}"; done
  printf -v "$1" '%s' "${__bn_b##*/}"
}

_SILOAI_UNAME_S=""
_siloai_uname_s_var() {
  [ -n "$_SILOAI_UNAME_S" ] || _SILOAI_UNAME_S="$(uname -s)"
  printf -v "$1" '%s' "$_SILOAI_UNAME_S"
}

# dl <url> <dest> — download to a file, fail loudly after bounded, resumed retries.
# WHY: the rebuild job runs on slow links (26-50 KB/s measured 2026-11-25/27); a fixed --max-time 120 cut
# a large download four times in a row (curl exit 28). A transfer now fails only when it stalls (below
# SILOAI_DL_MIN_RATE bytes/s for SILOAI_DL_STALL_SECS), and each retry resumes the partial file (-C -).
# WARN: dest is emptied first, so a partial file left by an earlier build (a cache mount) is never resumed.
dl() {
  local url="$1" dest="$2" tries="${SILOAI_DL_TRIES:-4}" delay="${SILOAI_DL_RETRY_DELAY:-10}" n=1 rc
  : >"$dest"
  while :; do
    rc=0
    curl -fsSL --connect-timeout "${SILOAI_DL_CONNECT_TIMEOUT:-30}" \
      --speed-limit "${SILOAI_DL_MIN_RATE:-1024}" --speed-time "${SILOAI_DL_STALL_SECS:-120}" \
      --retry 3 --retry-delay 5 --retry-all-errors -C - "$url" -o "$dest" || rc=$?
    [ "$rc" != 0 ] || return 0
    # WHY: 33 = the server refuses a resumed range; the next attempt starts over.
    [ "$rc" != 33 ] || : >"$dest"
    if [ "$n" -ge "$tries" ]; then
      siloai_warn "download failed after $n attempts (curl exit $rc): $url"; return "$rc"
    fi
    siloai_warn "download attempt $n of $tries failed (curl exit $rc); retrying in ${delay}s: $url"
    sleep "$delay"; n=$((n + 1)); delay=$((delay * 2))
  done
}

# dl_verify <url> <dest> [sha256] — download to a FILE (never pipe curl|sh); if a sha256
# is given, verify it (fail on mismatch); else warn that the download is unpinned. Lets a
# build pin installer scripts via *_SHA256 build-args without fragile defaults.
dl_verify() {
  local url="$1" dest="$2" want="${3:-}"
  dl "$url" "$dest"
  if [ -n "$want" ]; then
    printf '%s  %s\n' "$want" "$dest" | sha256sum -c - >/dev/null 2>&1 \
      || { siloai_warn "SHA256 mismatch for $url"; return 1; }
  else
    siloai_warn "unpinned installer download: $url (set its *_SHA256 to pin+verify)"
  fi
}

# dl_cached <url> <dest> <sha256> — dl_verify through $SILOAI_DL_CACHE (default /opt/dl, a build cache
# mount), keyed by the sha256. WHY: a pinned artifact that verified once is never fetched again, so a stalled
# upstream (Hydra timeouts, weekly rebuild 2026-11-27) cannot fail a rebuild that already has it.
dl_cached() {
  local url="$1" dest="$2" want="${3:-}" cache="${SILOAI_DL_CACHE:-/opt/dl}"
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || { siloai_warn "dl_cached needs a sha256 for $url"; return 1; }
  if [ -f "$cache/$want" ] && printf '%s  %s\n' "$want" "$cache/$want" | sha256sum -c - >/dev/null 2>&1; then
    cp "$cache/$want" "$dest"
    return 0
  fi
  dl_verify "$url" "$dest" "$want" || return
  # WARN: a cache that cannot be written only costs the next build a download; it never fails this one.
  if mkdir -p "$cache" 2>/dev/null && cp "$dest" "$cache/.$want.$$" 2>/dev/null; then
    mv -f "$cache/.$want.$$" "$cache/$want"
  else
    rm -f "$cache/.$want.$$" 2>/dev/null || true
  fi
  return 0
}

# npm_release_age_excludes <package> — prints the npm --min-release-age-exclude flags (one per line) that exempt
# an agent package and what its publisher releases with it (a scope's sibling packages, `<name>-*` platform
# packages) from NPM_CONFIG_MIN_RELEASE_AGE. WHY (ticket-137): the agent version is chosen exactly before the
# build (the rebuild cooldown, or a critical bypass), so only its third-party dependencies need the window;
# measured with npm 11.19.1: pi 1.7.0 needs @earendil-works/pi-agent-core 1.7.0 from the same day.
npm_release_age_excludes() {
  case "$1" in
    @*/*) printf '%s\n' "--min-release-age-exclude=${1%%/*}/*" ;;
    *)    printf '%s\n' "--min-release-age-exclude=$1" "--min-release-age-exclude=$1-*" ;;
  esac
}

# gh_latest_tag <owner/repo> -> latest release tag_name (empty on failure)
gh_latest_tag() {
  curl -fsSL --connect-timeout 30 --max-time 90 --retry 3 --retry-all-errors "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
    | grep -oP '"tag_name"\s*:\s*"\K[^"]+' | sed -n '1p'
}

# gh_asset_url <owner/repo> <ERE> -> first browser_download_url matching the pattern
gh_asset_url() {
  curl -fsSL --connect-timeout 30 --max-time 90 --retry 3 --retry-all-errors "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
    | grep -oP '"browser_download_url"\s*:\s*"\K[^"]+' | grep -E "$2" | sed -n '1p'
}

# gh_asset <owner/repo> <name-ERE> -> "url\tsha256hex" for the first asset whose NAME matches the
# pattern (the sha256 is GitHub's API-published per-asset digest; empty if the release predates it).
# Lets release-bin downloads be verified WITHOUT pinning a version — keeps @latest freshness.
gh_asset() {
  curl -fsSL --connect-timeout 30 --max-time 90 --retry 3 --retry-all-errors "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
    | python3 -c '
import json,sys,re
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
pat=re.compile(sys.argv[1])
for a in d.get("assets",[]):
    if pat.search(a.get("name","")):
        dg=(a.get("digest") or "").split(":")[-1]
        print(a.get("browser_download_url","")+"\t"+dg); break' "$2"
}

# install_bin <src-file> <name> — place an executable on PATH for all users
install_bin() { install -Dm755 "$1" "/usr/local/bin/$2"; }

# WHY: distro firmware packages win; QEMU's own edk2 sits in share/qemu beside its binary (Nix, source builds).
siloai_arm64_uefi() {
  local share="${2:-/usr/share}" qbin qshare="" f
  local -a codes=( "$share/AAVMF/AAVMF_CODE.fd" "$share/qemu-efi-aarch64/QEMU_EFI.fd" "$share/edk2/aarch64/QEMU_EFI.fd" ) vars=()
  UEFI_CODE=""; UEFI_VARS=""
  if qbin="$(command -v "$1" 2>/dev/null)" && qbin="$(readlink -f "$qbin")"; then
    qshare="$(readlink -f "$(dirname "$qbin")/../share/qemu" 2>/dev/null)" || qshare=""
    [ -z "$qshare" ] || codes+=( "$qshare/edk2-aarch64-code.fd" )
  fi
  for f in "${codes[@]}"; do [ -f "$f" ] && { UEFI_CODE="$f"; break; }; done
  [ -n "$UEFI_CODE" ] || return 1
  case "$UEFI_CODE" in
    "$share/AAVMF/AAVMF_CODE.fd") vars=( "$share/AAVMF/AAVMF_VARS.fd" ) ;;
    # WHY: QEMU 11 renamed edk2-arm-vars.fd (QEMU <= 10.2, nixos-26.05) to edk2-aarch64-vars.fd.
    "$qshare/edk2-aarch64-code.fd") vars=( "$qshare/edk2-aarch64-vars.fd" "$qshare/edk2-arm-vars.fd" ) ;;
  esac
  for f in ${vars[@]+"${vars[@]}"}; do [ -f "$f" ] && { UEFI_VARS="$f"; break; }; done
  return 0
}

# host-side: pick a container runtime (build.sh / run.sh)
SILOAI_APPLE_CONTAINER_DOC="docs/docker-and-apple-container.md#apple-container-not-supported-yet"

# siloai_refuse_apple_container <runtime> — exit status 2 with the documentation pointer for Apple `container`.
siloai_refuse_apple_container() {
  local _b
  _siloai_basename_var _b "$1"
  [ "$_b" = container ] || return 0
  echo "siloai: the Apple 'container' runtime is not supported yet; use Docker or podman (SILOAI_RUNTIME=docker|podman)." \
       "Why, and what it needs: src/siloai/$SILOAI_APPLE_CONTAINER_DOC" >&2
  return 2
}

# siloai_runtime -> podman | docker: $SILOAI_RUNTIME, else [defaults] container_runtime, else the first
# installed of podman, docker. WHY: the config key exists because a Mac with both installed would otherwise
# get podman; bootstrap.sh writes it. It is not `[defaults] runtime`, which already selects container|vm.
_siloai_runtime_var() {
  local __rt_out="$1" __rt_r
  if [ -n "${SILOAI_RUNTIME:-}" ]; then
    siloai_refuse_apple_container "$SILOAI_RUNTIME" || return 2
    printf -v "$__rt_out" '%s' "$SILOAI_RUNTIME"; return 0
  fi
  _siloai_config_get_var __rt_r defaults container_runtime
  case "$__rt_r" in
    '') ;;
    podman|docker) printf -v "$__rt_out" '%s' "$__rt_r"; return 0 ;;
    container) siloai_refuse_apple_container container; return 2 ;;
    *) siloai_warn "config container_runtime '$__rt_r' is not podman or docker"; return 2 ;;
  esac
  for __rt_r in podman docker; do have "$__rt_r" && { printf -v "$__rt_out" '%s' "$__rt_r"; return 0; }; done
  echo "siloai: no container runtime (podman/docker) found; install podman or docker, then build the image with bootstrap.sh (bootstrap.sh --check lists every prerequisite)" >&2; return 1
}
siloai_runtime() {
  local _rt
  _siloai_runtime_var _rt || return $?
  printf '%s\n' "$_rt"
}

# siloai_docker_desktop <runtime> — status 0 when <runtime> is Docker Desktop (a Linux VM on macOS/Windows).
# SILOAI_DOCKER_DESKTOP=1|0 overrides the `docker info` probe (tests, or a probe that is slow to answer).
siloai_docker_desktop() {
  local _b
  _siloai_basename_var _b "$1"
  [ "$_b" = docker ] || return 1
  case "${SILOAI_DOCKER_DESKTOP:-}" in 1) return 0 ;; 0) return 1 ;; esac
  case "$("$1" info --format '{{.OperatingSystem}}' 2>/dev/null)" in *"Docker Desktop"*) return 0 ;; esac
  return 1
}

# siloai_podman_remote <runtime> — status 0 when <runtime> is a podman REMOTE client: always on macOS (its
# client is remote-only, talking to podman machine), or with CONTAINER_HOST / CONTAINER_CONNECTION set.
# SILOAI_PODMAN_REMOTE=1|0 overrides, for example for `[engine] remote = true` in containers.conf.
# WHY: no `podman info` probe; it takes seconds and would run on every launch.
siloai_podman_remote() {
  local _b _os
  _siloai_basename_var _b "$1"
  [ "$_b" = podman ] || return 1
  case "${SILOAI_PODMAN_REMOTE:-}" in 1) return 0 ;; 0) return 1 ;; esac
  [ -z "${CONTAINER_HOST:-}" ] && [ -z "${CONTAINER_CONNECTION:-}" ] || return 0
  _siloai_uname_s_var _os
  [ "$_os" = Darwin ]
}

# siloai_podman_isolation_globals <runtime> / siloai_podman_isolation_run_flags <runtime> — the flags that keep
# containers.conf and mounts.conf defaults from adding host environment or mounts to a scoped or project
# container (siloai_launch_host_defaults_off).
# WARN: a remote client registers neither --default-mounts-file nor --env-host (local-only options) and
# exits 125 on them; for it, siloai_podman_remote_policy_check verifies the service side instead.
siloai_podman_isolation_globals() {
  local _b
  _siloai_basename_var _b "$1"
  [ "$_b" = podman ] || return 0
  siloai_podman_remote "$1" || printf -- '--default-mounts-file=/dev/null'
}
siloai_podman_isolation_run_flags() {
  local _b
  _siloai_basename_var _b "$1"
  [ "$_b" = podman ] || return 0
  siloai_podman_remote "$1" || printf -- '--env-host=false'
}

# _siloai_podman_remote_target <runtime> — resolve the active remote engine to "<machine>\t<ssh_user>"
# using CONTAINER_HOST (first precedence), CONTAINER_CONNECTION, or the default system connection.
# Fails when the selected connection cannot be mapped to a podman machine via `podman machine ssh`.
_siloai_podman_remote_target() {
  local rt="$1" conns machines name uri def conn_name="" m
  conns="$("$rt" system connection list --format '{{.Name}}\t{{.URI}}\t{{.Default}}' 2>/dev/null)" || return 1
  machines="$("$rt" machine list --format '{{.Name}}' 2>/dev/null)" || return 1

  if [ -n "${CONTAINER_HOST:-}" ]; then
    while IFS=$'\t' read -r name uri def; do
      [ "$uri" = "$CONTAINER_HOST" ] || continue
      conn_name="${name%\*}"; break
    done <<< "$conns"
  elif [ -n "${CONTAINER_CONNECTION:-}" ]; then
    while IFS=$'\t' read -r name uri def; do
      name="${name%\*}"
      [ "$name" = "$CONTAINER_CONNECTION" ] || continue
      conn_name="$name"; break
    done <<< "$conns"
  else
    while IFS=$'\t' read -r name uri def; do
      [ "$def" = true ] || continue
      conn_name="${name%\*}"; break
    done <<< "$conns"
  fi
  [ -n "$conn_name" ] || return 1

  while IFS= read -r m; do
    m="${m%\*}"
    [ -n "$m" ] || continue
    if [ "$conn_name" = "$m" ]; then
      printf '%s\t\n' "$m"; return 0
    elif [ "$conn_name" = "$m-root" ]; then
      printf '%s\troot\n' "$m"; return 0
    fi
  done <<< "$machines"
  return 1
}

# siloai_podman_remote_policy_check <runtime> — for a remote podman client, refuse (exit 2) unless the
# selected podman machine's own containers.conf and mounts.conf add no mounts and no host environment:
# the guarantee the local-only flags give on Linux. Reads them once per process through `podman machine ssh`.
# A mounts.conf entry counts only when its source exists in the machine (podman skips the others, such as
# Fedora's default /usr/share/rhel/secrets line).
# WHY: with a remote client the launcher's environment never reaches the service, but the service applies
# its own configuration. SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1 accepts a configuration verified by hand.
siloai_podman_remote_policy_check() {
  siloai_podman_remote "$1" || return 0
  [ "${SILOAI_PODMAN_REMOTE_CHECKED:-}" != 1 ] || return 0
  if [ "${SILOAI_PODMAN_REMOTE_TRUST_CONFIG:-}" = 1 ]; then export SILOAI_PODMAN_REMOTE_CHECKED=1; return 0; fi

  local target target_machine="" ssh_user="" out
  if ! target="$(_siloai_podman_remote_target "$1")"; then
    echo "siloai: podman remote: cannot verify the selected podman engine (not a known podman machine connection);" \
         "silo needs containers.conf/mounts.conf to add no mounts or host environment. Verify by hand, then set SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1" >&2
    return 2
  fi
  IFS=$'\t' read -r target_machine ssh_user <<< "$target"

  local ssh_cmd=("$1" machine ssh)
  [ -z "$ssh_user" ] || ssh_cmd+=(--username "$ssh_user")
  ssh_cmd+=(-- "$target_machine" sh -s)

  # WHY: podman machine ssh joins CLI arguments into one SSH command string, so `sh -c '...'` loses
  # quoting; feeding the script on stdin to `sh -s` preserves it cleanly and fails closed on unreadable files.
  out="$("${ssh_cmd[@]}" 2>/dev/null <<'EOF'
err=0
check_mounts() {
  f="$1"
  if [ -e "$f" ] || [ -L "$f" ]; then
    if [ ! -r "$f" ]; then echo "UNREADABLE $f"; err=1; return; fi
    while IFS= read -r l || [ -n "$l" ]; do
      t="${l#"${l%%[![:space:]]*}"}"
      case "$t" in ""|"#"*) continue ;; esac
      [ ! -e "${t%%:*}" ] || echo "FINDING $f: $l"
    done < "$f" || { echo "UNREADABLE $f"; err=1; }
  fi
}
check_conf() {
  f="$1"
  if [ -e "$f" ] || [ -L "$f" ]; then
    if [ ! -r "$f" ]; then echo "UNREADABLE $f"; err=1; return; fi
    awk -v f="$f" '
      /^[[:space:]]*env_host[[:space:]]*=[[:space:]]*true([[:space:]]*(#.*)?$)/ { print "FINDING " f ": " $0 }
      /^[[:space:]]*mounts[[:space:]]*=/ && $0 !~ /=[[:space:]]*\[[[:space:]]*\][[:space:]]*(#.*)?$/ { print "FINDING " f ": " $0 }
    ' "$f" || { echo "UNREADABLE $f"; err=1; }
  fi
}
check_conf_dir() {
  d="$1"
  if [ -e "$d" ] || [ -L "$d" ]; then
    if [ ! -d "$d" ] || [ ! -r "$d" ] || [ ! -x "$d" ]; then echo "UNREADABLE $d"; err=1; return; fi
    for f in "$d"/*.conf; do check_conf "$f"; done
  fi
}
check_mounts /usr/share/containers/mounts.conf
check_mounts /etc/containers/mounts.conf
check_mounts "$HOME/.config/containers/mounts.conf"
[ "$HOME" = /root ] || check_mounts /root/.config/containers/mounts.conf
check_conf /usr/share/containers/containers.conf
check_conf_dir /usr/share/containers/containers.conf.d
check_conf /etc/containers/containers.conf
check_conf_dir /etc/containers/containers.conf.d
check_conf "$HOME/.config/containers/containers.conf"
check_conf_dir "$HOME/.config/containers/containers.conf.d"
if [ "$HOME" != /root ]; then
  check_conf /root/.config/containers/containers.conf
  check_conf_dir /root/.config/containers/containers.conf.d
fi
if [ "$err" -eq 0 ]; then echo CHECKED; fi
EOF
)" || out=""

  if grep -q '^FINDING ' <<<"$out"; then
    printf '%s\n' "$out" | sed -n 's/^FINDING /siloai: podman remote: the machine adds to every container: /p' >&2
    echo "siloai: podman remote: remove those entries in the podman machine (project containers get no default mounts or host environment)" >&2
    return 2
  fi
  if grep -q '^UNREADABLE ' <<<"$out"; then
    printf '%s\n' "$out" | sed -n 's/^UNREADABLE /siloai: podman remote: unreadable configuration in machine: /p' >&2
  fi
  case "$out" in *CHECKED*) ;; *)
    echo "siloai: podman remote: cannot read the podman machine's containers.conf/mounts.conf (podman machine ssh failed);" \
         "silo needs them to add no mounts or host environment. Verify by hand, then set SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1" >&2
    return 2 ;;
  esac
  export SILOAI_PODMAN_REMOTE_CHECKED=1
}

# siloai_run_user_args <runtime> — the `run` flag mapping host uid -> dev (uid 1000).
#   podman: rootless userns keep-id   ·   docker: --user uid:gid   ·   Docker Desktop: --user 1000:1000
# WHY: Docker Desktop shares host files through its VM, not by host uid, and a Mac uid (501:20) cannot
# write the image's uid-1000 /opt/npm-global.
_siloai_run_user_args_var() {
  local __ua_out="$1" __ua_b
  _siloai_basename_var __ua_b "$2"
  case "$__ua_b" in
    podman) printf -v "$__ua_out" '%s' "--userns=keep-id:uid=1000,gid=1000" ;;
    docker) if siloai_docker_desktop "$2"; then printf -v "$__ua_out" '%s' '--user=1000:1000'
            else printf -v "$__ua_out" '%s' "--user=$(id -u):$(id -g)"; fi ;;
    *)      printf -v "$__ua_out" '%s' "" ;;
  esac
}
siloai_run_user_args() {
  local _v
  _siloai_run_user_args_var _v "$1"
  [ -z "$_v" ] || printf '%s' "$_v"
}

# siloai_tmpfs_owner <runtime> — the owner option that makes a tmpfs /home/dev writable by the run user.
_siloai_tmpfs_owner_var() {
  local __to_out="$1" __to_b
  _siloai_basename_var __to_b "$2"
  case "$__to_b" in
    docker) if siloai_docker_desktop "$2"; then printf -v "$__to_out" '%s' 'uid=1000,gid=1000'
            else printf -v "$__to_out" 'uid=%s,gid=%s' "$(id -u)" "$(id -g)"; fi ;;
    *)      printf -v "$__to_out" '%s' 'U' ;;
  esac
}
siloai_tmpfs_owner() {
  local _v
  _siloai_tmpfs_owner_var _v "$1"
  printf '%s' "$_v"
}

# siloai_docker_builder_args <runtime> — `--builder <name>` for SILOAI_DOCKER_BUILDER, after checking that
# the builder uses the `docker` driver. WHY: only that driver loads built images into the local store, and
# the custom, organisation and project builds use local images in FROM. The user's selection never changes.
siloai_docker_builder_args() {
  local _b
  _siloai_basename_var _b "$1"
  [ "$_b" = docker ] || return 0
  local name="${SILOAI_DOCKER_BUILDER:-}" driver
  if [ -n "$name" ] && ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$ ]]; then
    echo "siloai: SILOAI_DOCKER_BUILDER '$name' is not a builder name" >&2; return 2
  fi
  driver="$("$1" buildx inspect ${name:+"$name"} 2>/dev/null | awk '/^Driver:/ && !found++ { print $2 }')"
  if [ "$driver" != docker ]; then
    echo "siloai: the Docker builder ${name:-(current)} uses the '${driver:-unknown}' driver; silo builds need the 'docker'" \
         "driver (it loads images into the local store). Select one for silo only with SILOAI_DOCKER_BUILDER=desktop-linux" \
         "(or 'default'); see 'docker buildx ls'." >&2
    return 2
  fi
  [ -z "$name" ] || printf -- '--builder %s' "$name"
}

# WHY: DOCKER_CONTEXT applies one context to every docker call of this process and its children (Python
# helpers included) without `docker context use`, which would change the user's other Docker work.
if [ -n "${SILOAI_DOCKER_CONTEXT:-}" ]; then
  if [[ "$SILOAI_DOCKER_CONTEXT" =~ ^[A-Za-z0-9][A-Za-z0-9_.+-]{0,127}$ ]]; then
    export DOCKER_CONTEXT="$SILOAI_DOCKER_CONTEXT"
  else
    echo "siloai: SILOAI_DOCKER_CONTEXT '$SILOAI_DOCKER_CONTEXT' is not a context name" >&2
    return 2 2>/dev/null || exit 2
  fi
fi

# siloai_host_gateway <runtime> — hostname the guest uses to reach a host-run service.
_siloai_host_gateway_var() {
  case "$2" in
    docker) printf -v "$1" '%s' host.docker.internal ;;
    *)      printf -v "$1" '%s' host.containers.internal ;;
  esac
}
siloai_host_gateway() {
  local _gw
  _siloai_host_gateway_var _gw "$1"
  printf '%s\n' "$_gw"
}

# siloai_session_key <agent> <runtime> <tier> <distro> [nonce] — stable id for
# project+identity, so a reconnect finds the same running session. A nonce makes
# `silo new` distinct without changing normal reconnect keys. Uses $PWD as the project.
siloai_session_key() {
  local material="${PWD}|$1|$2|$3|$4"
  [ -n "${5:-}" ] && material="${material}|$5"
  printf '%s' "$material" | siloai_sha256 | cut -c1-12
}
# WHY: macOS has shasum but no sha256sum, and the host launcher runs there.
siloai_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}
siloai_session_nonce() {
  printf '%s-%s-%s' "$(date +%s%N 2>/dev/null || date +%s)" "${BASHPID:-$$}" "${RANDOM:-0}"
}

# persistent VM session registry: silo-vm writes $(siloai_vm_regdir)/<key>.json with
# {qemu_pid, ssh_port, overlay, vfsd_pid, agent, project, …}; silo ls/stop read it.
siloai_vm_regdir() { echo "${XDG_STATE_HOME:-$HOME/.local/state}/siloai/vms"; }
siloai_reg_get() { jq -r --arg k "$2" '.[$k] // "" | tostring' "$1" 2>/dev/null || true; }

_siloai_distro_var() {
  local __dt_out="$1" __dt_d="${SILOAI_DISTRO:-}"
  [ -n "$__dt_d" ] || _siloai_config_get_var __dt_d defaults distro
  __dt_d="${__dt_d:-debian}"
  case "$__dt_d" in
    debian|fedora|tumbleweed) printf -v "$__dt_out" '%s' "$__dt_d" ;;
    *) siloai_warn "unsupported distro '$__dt_d' (use debian|fedora|tumbleweed)"; return 2 ;;
  esac
}
siloai_distro() {
  local _d
  _siloai_distro_var _d || return $?
  printf '%s\n' "$_d"
}

# siloai_distro_os_id <distro> — the /etc/os-release ID an image of that distro reports.
siloai_distro_os_id() { case "$1" in tumbleweed) echo opensuse-tumbleweed ;; *) echo "$1" ;; esac; }
# siloai_os_id_distro <os-release ID> — the distro name of an os-release ID (the ID itself if unknown).
# WARN: keep in step with OS_RELEASE_IDS in silo-core project_image.
siloai_os_id_distro() { case "$1" in opensuse-tumbleweed) echo tumbleweed ;; *) echo "$1" ;; esac; }
# siloai_image_os_id <runtime> <image> [platform] — the os-release ID of an image, read without network.
siloai_image_os_id() {
  "$1" run --rm --network=none ${3:+--platform "linux/$3"} --entrypoint cat "$2" /etc/os-release 2>/dev/null \
    | sed -n 's/^ID=//p' | tr -d "\"'" | sed -n '1p'
}

# siloai_org_name_ok <name> — an organisation name: ^[a-z][a-z0-9-]{1,30}$ and not a distro name.
siloai_org_name_ok() {
  [[ "$1" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || return 1
  case "$1" in debian|fedora|tumbleweed|custom|org) return 1 ;; esac
}

# siloai_org -> the organisation of layer=org ($SILOAI_ORG, else [defaults] org), validated.
_siloai_org_var() {
  local __og_out="$1" __og_o="${SILOAI_ORG:-}"
  [ -n "$__og_o" ] || _siloai_config_get_var __og_o defaults org
  [ -n "$__og_o" ] || { siloai_warn "layer org needs an organisation: set org = \"<name>\" in [defaults] or SILOAI_ORG"; return 2; }
  siloai_org_name_ok "$__og_o" || { siloai_warn "organisation '$__og_o' must match ^[a-z][a-z0-9-]{1,30}\$ and not be a distro name"; return 2; }
  printf -v "$__og_out" '%s' "$__og_o"
}
siloai_org() {
  local _o
  _siloai_org_var _o || return $?
  printf '%s\n' "$_o"
}

# siloai_image -> the image to run. Honours $SILOAI_IMAGE; else resolves from layer + distro:
#   base   -> siloai-<distro>            (lean PUBLIC base; default)
#   org    -> siloai-org-<org>-<distro>  (public organisation layer, org/build.sh; SILOAI_LAYER=org)
#   custom -> siloai-custom-<distro>     (private; opt-in via SILOAI_LAYER=custom)
# Debian custom falls back to the legacy unsuffixed `siloai-custom` (always Debian) until it's
# rebuilt with a distro suffix, so existing setups keep working.
_siloai_image_var() {
  local __im_out="$1" __im_cfg_img __im_d __im_layer __im_org __im_rt
  if [ -n "${SILOAI_IMAGE:-}" ]; then printf -v "$__im_out" '%s' "$SILOAI_IMAGE"; return 0; fi
  # config can pin an exact image ([defaults].image, mirrors $SILOAI_IMAGE) or just the layer
  # ([defaults].layer, mirrors $SILOAI_LAYER); env still wins. The built-in default stays the
  # PUBLIC base, so a fresh clone with NO config never silently runs the private layer (F15).
  _siloai_config_get_var __im_cfg_img defaults image
  if [ -n "$__im_cfg_img" ]; then printf -v "$__im_out" '%s' "$__im_cfg_img"; return 0; fi
  _siloai_distro_var __im_d || return $?
  __im_layer="${SILOAI_LAYER:-}"
  [ -n "$__im_layer" ] || _siloai_config_get_var __im_layer defaults layer
  __im_layer="${__im_layer:-base}"
  if [ "$__im_layer" = org ]; then
    _siloai_org_var __im_org || return $?
    printf -v "$__im_out" '%s' "siloai-org-$__im_org-$__im_d:latest"
  elif [ "$__im_layer" = custom ]; then
    _siloai_runtime_var __im_rt 2>/dev/null || __im_rt=podman
    if [ "$__im_d" = debian ] && ! "$__im_rt" image inspect "siloai-custom-$__im_d:latest" >/dev/null 2>&1; then
      printf -v "$__im_out" '%s' "siloai-custom:latest"
    else printf -v "$__im_out" '%s' "siloai-custom-$__im_d:latest"; fi
  else
    printf -v "$__im_out" '%s' "siloai-$__im_d:latest"
  fi
}
siloai_image() {
  local _img
  _siloai_image_var _img || return $?
  printf '%s\n' "$_img"
}

# siloai_adhoc_image — for zero-config launches outside a .silo/ tree (ticket-151):
# prefers the local custom image when present and falls back to siloai_image() otherwise.
# Any pinned image or layer (SILOAI_IMAGE, SILOAI_LAYER, [defaults].image or [defaults].layer) wins.
_siloai_adhoc_image_var() {
  local __aout="$1" __acfg_img __acfg_layer __ad __art
  if [ -n "${SILOAI_IMAGE:-}" ]; then printf -v "$__aout" '%s' "$SILOAI_IMAGE"; return 0; fi
  _siloai_config_get_var __acfg_img defaults image
  if [ -n "$__acfg_img" ]; then printf -v "$__aout" '%s' "$__acfg_img"; return 0; fi
  _siloai_config_get_var __acfg_layer defaults layer
  if [ -n "${SILOAI_LAYER:-}" ] || [ -n "$__acfg_layer" ]; then
    _siloai_image_var "$__aout"; return $?
  fi
  _siloai_distro_var __ad || return $?
  _siloai_runtime_var __art 2>/dev/null || __art=podman
  if "$__art" image inspect "siloai-custom-$__ad:latest" >/dev/null 2>&1; then
    printf -v "$__aout" '%s' "siloai-custom-$__ad:latest"; return 0
  elif [ "$__ad" = debian ] && "$__art" image inspect "siloai-custom:latest" >/dev/null 2>&1; then
    printf -v "$__aout" '%s' "siloai-custom:latest"; return 0
  fi
  printf -v "$__aout" '%s' "siloai-$__ad:latest"
}
siloai_adhoc_image() {
  local _img
  _siloai_adhoc_image_var _img || return $?
  printf '%s\n' "$_img"
}

# config (~/.config/siloai/config.toml)
# A tiny TOML subset: [section] headers (incl. [agent.<name>]) and `key = "value"`.
# Read by silo/run.sh/silo-vm.sh; precedence is applied by siloai_setting.
# WHY: the parsed entries live in one scalar ("\n<section>/<key>=<value>" per key), not an associative
# array: `declare -A` in a file sourced from a function is function-local, and `declare -gA` needs bash 4.2.
_SILOAI_CFG_DATA=""
_SILOAI_CFG_CACHED=0
_SILOAI_CFG_LOADED_FILE=""

# siloai_config_file -> the config path ($SILOAI_CONFIG override, else XDG)
_siloai_config_file_var() {
  printf -v "$1" '%s' "${SILOAI_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/siloai/config.toml}"
}
siloai_config_file() {
  local _f
  _siloai_config_file_var _f
  printf '%s\n' "$_f"
}

# WHY: parses the line-based config.toml subset in Bash once per invocation (when cached via
# siloai_config_load) to avoid spawning awk on every lookup while keeping first-match-wins semantics.
_siloai_config_parse_file() {
  local _file="$1" _line _l _cur="" _h _k _v _ck
  _SILOAI_CFG_DATA=$'\n'
  [ -f "$_file" ] && [ -r "$_file" ] || return 1
  [ -s "$_file" ] || return 0
  while IFS= read -r _line || [ -n "$_line" ]; do
    _line="${_line%$'\r'}"
    _l="${_line#"${_line%%[![:space:]]*}"}"
    case "$_l" in
      ''|'#'*) continue ;;
      '['*)
        _h="${_l#\[}"
        _h="${_h#"${_h%%[![:space:]]*}"}"
        # WARN: only a closed header loses the blanks before `]`; `[agent.x ` keeps them and so matches no
        # section, exactly as the awk reader did.
        case "$_h" in *']'*) _h="${_h%%\]*}"; _h="${_h%"${_h##*[![:space:]]}"}" ;; esac
        _cur="$_h"
        continue ;;
    esac
    case "$_l" in
      *=*)
        _k="${_l%%=*}"
        _k="${_k%"${_k##*[![:space:]]}"}"
        case "$_cur" in ''|*[!A-Za-z0-9_.-]*) continue ;; esac
        case "$_k" in ''|*[!A-Za-z0-9_.-]*) continue ;; esac
        _ck="$_cur/$_k"
        case "$_SILOAI_CFG_DATA" in *$'\n'"$_ck="*) continue ;; esac
        _v="${_l#*=}"
        _v="${_v#"${_v%%[![:space:]]*}"}"
        case "$_v" in
          '"'*)
            _v="${_v#\"}"
            _v="${_v%%\"*}" ;;
          *)
            _v="${_v%%#*}"
            _v="${_v%"${_v##*[![:space:]]}"}" ;;
        esac
        _SILOAI_CFG_DATA+="$_ck=$_v"$'\n' ;;
    esac
  done < "$_file"
  return 0
}

siloai_config_load() {
  local _file
  _siloai_config_file_var _file
  _SILOAI_CFG_CACHED=1
  _SILOAI_CFG_LOADED_FILE="$_file"
  _siloai_config_parse_file "$_file" || true
}

# siloai_config_lookup <section> <key> -> value (stdout); status 1 when the key is absent or there is no file.
# WHY: the one config.toml reader; a key set to "" is present, so it still overrides [defaults].
_siloai_config_lookup_var() {
  local __cl_out="$1" __cl_sec="$2" __cl_key="$3" __cl_file __cl_ck
  printf -v "$__cl_out" '%s' ""
  case "$__cl_sec" in ''|*[!A-Za-z0-9_.-]*) return 1 ;; esac
  case "$__cl_key" in ''|*[!A-Za-z0-9_.-]*) return 1 ;; esac
  _siloai_config_file_var __cl_file
  if [ "$_SILOAI_CFG_CACHED" = 1 ]; then
    if [ "$__cl_file" != "$_SILOAI_CFG_LOADED_FILE" ]; then
      _SILOAI_CFG_LOADED_FILE="$__cl_file"
      _siloai_config_parse_file "$__cl_file" || true
    fi
  else
    _siloai_config_parse_file "$__cl_file" || return 1
  fi
  __cl_ck="$__cl_sec/$__cl_key"
  case "$_SILOAI_CFG_DATA" in *$'\n'"$__cl_ck="*) ;; *) return 1 ;; esac
  __cl_ck="${_SILOAI_CFG_DATA#*$'\n'"$__cl_ck="}"
  printf -v "$__cl_out" '%s' "${__cl_ck%%$'\n'*}"
  return 0
}
siloai_config_lookup() {
  local _v
  _siloai_config_lookup_var _v "$1" "$2" || return 1
  printf '%s\n' "$_v"
}

# siloai_config_get <section> <key> -> value (stdout; empty if unset / no file)
_siloai_config_get_var() {
  _siloai_config_lookup_var "$1" "$2" "$3" || printf -v "$1" '%s' ""
}
# WHY: like the old awk reader, a key present with an empty value prints an empty line; an absent key prints nothing.
siloai_config_get() { siloai_config_lookup "$1" "$2" || true; }

# siloai_setting <agent> <key> <default> -> [agent.X].key | [defaults].key | default
_siloai_setting_var() {
  local __sv
  if _siloai_config_lookup_var __sv "agent.$2" "$3" && [ -n "$__sv" ]; then
    printf -v "$1" '%s' "$__sv"; return 0
  fi
  if _siloai_config_lookup_var __sv defaults "$3" && [ -n "$__sv" ]; then
    printf -v "$1" '%s' "$__sv"; return 0
  fi
  printf -v "$1" '%s' "$4"
}
siloai_setting() {
  local _v
  _siloai_setting_var _v "$1" "$2" "$3"
  printf '%s\n' "$_v"
}

# WARN: mirrors the Containerfile.* ENV PATH with the home's ~/.local/bin (snapshot helper scripts) in
# front; keep both in sync.
SILOAI_CONTAINER_PATH=/home/dev/.local/bin:/opt/npm-global/bin:/opt/siloai/bin:/opt/mise/shims:/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin

# siloai_rewrite_host <value> <new-host> — replace localhost/127.0.0.1 with <new-host>
# ONLY where it is the URL host (after `//` or `@`, or at the start; before `:`, `/`, or
# end-of-string), so a path/query substring like 'localhost-cache' is left intact.
siloai_rewrite_host() {
  case "$1" in
    *localhost*|*127.0.0.1*)
      printf '%s' "$1" | sed -E "s#(^|//|@)(localhost|127\\.0\\.0\\.1)(:|/|\$)#\\1$2\\3#g" ;;
    *) printf '%s' "$1" ;;
  esac
}
