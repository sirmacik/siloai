#!/usr/bin/env bash
# WARN: SILOAI_TEST_UPDATE_ARGV=1 rewrites the fixtures from the current run.sh; review the diff before committing it.

la_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  la_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

la_fix="$T_HERE/fixtures/launch-argv"
la_root="$(mktemp -d)"; T_TMP+=("$la_root"); la_root="$(cd "$la_root" && pwd -P)"
la_home="$la_root/home"; la_bin="$la_root/bin"; la_work="$la_root/work"
mkdir -p "$la_home/.ssh" "$la_home/.aws" "$la_home/.claude" "$la_home/.config/gh" "$la_bin" "$la_work"
: > "$la_home/.gitconfig"
# WHY: every runtime call a dry run makes (ps, info, image inspect) fails, so no host engine state leaks in.
for la_c in podman docker gh; do fake_runtime "$la_bin/$la_c" "exit 1"; done
la_cfg_empty="$la_root/empty.toml"; : > "$la_cfg_empty"
la_cfg_args="$la_root/args.toml"
printf '%s\n' '[podman]' 'args = "--memory=512m --pids-limit=99"' '[agent.claude]' 'podman_args = "--cpus=1"' \
  'mount_creds = "rw"' > "$la_cfg_args"
la_cfg_persist="$la_root/persist.toml"
printf '%s\n' '[agent.claude]' 'persist = "always"' > "$la_cfg_persist"
la_cfg_persist_none="$la_root/persist-none.toml"
printf '%s\n' '[defaults]' 'persist = "always"' 'mount_creds = "none"' > "$la_cfg_persist_none"
chmod 600 "$la_root"/*.toml

la_proj="$la_root/proj"; mkdir -p "$la_proj/.silo" "$la_proj/w"
printf '%s\n' 'version: 1' 'workspace: cwd' 'variants:' '  offline: {harden: true, network: none}' \
  '  tmp: {home: none}' > "$la_proj/.silo/silo.yaml"
chmod 600 "$la_proj/.silo/silo.yaml"

mkdir -m 700 "$la_root/gwctl"; la_sock="$la_root/gwctl/gw.sock"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$la_sock"; chmod 600 "$la_sock"

la_env() {
  local dir="$1" vars=()
  shift
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do vars+=( "$1" ); shift; done
  shift
  (cd "$dir" && env -i HOME="$la_home" PATH="$la_bin:/usr/bin:/bin" SILOAI_CONFIG="$la_cfg_empty" \
    SILOAI_RUNTIME=podman SILOAI_DRYRUN=1 ${vars[@]+"${vars[@]}"} bash "$REPO/run.sh" "$@" </dev/null 2>&1)
}
la_tty() {
  local dir="$1" vars=()
  shift
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do vars+=( "$1" ); shift; done
  shift
  python3 "$T_HERE/pty_run.py" --cwd "$dir" --timeout 60 -- env -i HOME="$la_home" PATH="$la_bin:/usr/bin:/bin" \
    SILOAI_CONFIG="$la_cfg_empty" SILOAI_RUNTIME=podman SILOAI_DRYRUN=1 ${vars[@]+"${vars[@]}"} \
    bash "$REPO/run.sh" "$@"
}
la_norm() {
  local uid gid
  uid="$(id -u)"; gid="$(id -g)"
  sed -e "s#$la_root#@ROOT@#g" -e "s#$REPO#@REPO@#g" \
      -e "s#--user=$uid:$gid#--user=@UID@:@GID@#g" \
      -E -e 's#siloai-[0-9a-f]{12}#siloai-@KEY@#g' -e 's#[0-9a-f]{64}#@HASH@#g' \
      -e 's/[[:space:]]+$//'
}
la_check() {
  local want="$la_fix/$1.txt" got
  got="$(printf '%s\n' "$2" | la_norm)"
  if [ "${SILOAI_TEST_UPDATE_ARGV:-0}" = 1 ]; then
    mkdir -p "$la_fix"; printf '%s\n' "$got" > "$want"; ok "argv: $1 (fixture written)"; return
  fi
  if [ ! -f "$want" ]; then fail "argv: $1" "no fixture $want"; return; fi
  if [ "$got" = "$(cat "$want")" ]; then ok "argv: $1"
  else fail "argv: $1" "differs from fixture: $(diff <(printf '%s\n' "$got") "$want" | sed -n '1,6p' | tr '\n' ' ')"; fi
}

L=SILOAI_DATA_PROFILE=legacy
la_check legacy-podman-claude         "$(la_env "$la_work" "$L" -- claude)"
la_check legacy-docker-claude         "$(la_env "$la_work" "$L" SILOAI_RUNTIME=docker SILOAI_DOCKER_DESKTOP=0 -- claude)"
la_check legacy-podman-config-args    "$(la_env "$la_work" "$L" SILOAI_CONFIG="$la_cfg_args" -- claude --extra)"
la_check legacy-podman-shell          "$(la_env "$la_work" "$L" -- shell)"
la_check legacy-podman-command        "$(la_env "$la_work" "$L" -- ls -la)"
la_check legacy-podman-print          "$(la_env "$la_work" "$L" -- --print claude 'say hi')"
la_check legacy-podman-env-url        "$(la_env "$la_work" "$L" ANTHROPIC_BASE_URL=http://localhost:9 ANTHROPIC_API_KEY=k -- claude)"
la_check legacy-podman-isolated       "$(la_env "$la_work" "$L" -- --isolated -- claude)"
la_check legacy-podman-isolated-harden "$(la_env "$la_work" "$L" SILOAI_DATA_HARDEN=true -- --isolated -- claude)"
la_check legacy-podman-remote         "$(la_env "$la_work" "$L" SILOAI_PODMAN_REMOTE=1 -- claude)"
la_check legacy-podman-persist        "$(la_tty "$la_work" "$L" SILOAI_CONFIG="$la_cfg_persist" -- claude)"
la_check legacy-docker-persist        "$(la_tty "$la_work" "$L" SILOAI_CONFIG="$la_cfg_persist" SILOAI_RUNTIME=docker SILOAI_DOCKER_DESKTOP=0 -- claude)"
la_check legacy-podman-persist-creds-none "$(la_tty "$la_work" "$L" SILOAI_CONFIG="$la_cfg_persist_none" -- claude --x)"
la_check legacy-podman-tty-ephemeral  "$(la_tty "$la_work" "$L" -- shell)"
la_check legacy-podman-persist-isolated "$(la_tty "$la_work" "$L" SILOAI_CONFIG="$la_cfg_persist" -- --isolated -- claude)"
la_check scoped-podman-claude         "$(la_env "$la_work" -- claude)"
la_check scoped-docker-claude         "$(la_env "$la_work" SILOAI_RUNTIME=docker SILOAI_DOCKER_DESKTOP=0 -- claude)"
la_check scoped-podman-config-args    "$(la_env "$la_work" SILOAI_CONFIG="$la_cfg_args" -- claude)"
la_check scoped-podman-isolated       "$(la_env "$la_work" -- --isolated -- claude)"
la_check scoped-podman-harden-none    "$(la_env "$la_work" SILOAI_DATA_HARDEN=true SILOAI_DATA_NETWORK=none -- claude)"
la_check scoped-podman-gateway        "$(la_env "$la_work" SILOAI_DATA_HARDEN=true SILOAI_DATA_NETWORK=gateway SILOAI_GATEWAY_SOCKET="$la_sock" SILOAI_GATEWAY_IDLE_TIMEOUT=5 -- claude)"
la_check scoped-podman-remote         "$(la_env "$la_work" SILOAI_PODMAN_REMOTE=1 -- claude)"
la_check scoped-podman-persist        "$(la_tty "$la_work" SILOAI_CONFIG="$la_cfg_persist" -- claude)"
la_check project-podman-claude        "$(la_env "$la_proj/w" -- claude)"
la_check project-docker-claude        "$(la_env "$la_proj/w" SILOAI_RUNTIME=docker SILOAI_DOCKER_DESKTOP=0 -- claude)"
la_check project-podman-offline       "$(la_env "$la_proj/w" -- --variant offline claude)"
la_check project-podman-home-none     "$(la_env "$la_proj/w" -- --variant tmp shell)"
la_check project-podman-remote        "$(la_env "$la_proj/w" SILOAI_PODMAN_REMOTE=1 -- claude)"
la_check project-podman-persist       "$(la_tty "$la_proj/w" SILOAI_CONFIG="$la_cfg_persist" -- claude)"

la_builder() {
  (HERE="$REPO"; . "$REPO/lib/launch.sh" || exit 1
   CTR_RUNTIME=podman; CTR_IMAGE=img; CTR_WORKDIR=/w; CTR_GLOBAL=( --default-mounts-file=/dev/null )
   CTR_USER=( --userns=keep-id ); CTR_DEFAULTS=( --env-host=false ); CTR_HARDEN=( --cap-drop=ALL )
   CTR_NETWORK=( --network=none ); CTR_BIND_SECURITY=(); CTR_ENV=( -e A ); CTR_ADDHOST=(); CTR_MOUNTS=( -v /a:/a )
   CTR_EXTRA=(); CTR_TRANSPORT=( t -- ); CTR_TTY=( -it ); CTR_STDIN=( --detach-keys= )
   CTR_SESSION_NAME=s; CTR_SESSION_LABELS=( --label l=1 ); CTR_SESSION_HELPER=/h
   siloai_container_argv "$1" cmd arg && printf '%s ' "${CONTAINER_ARGV[@]}")
}
assert_eq "builder: run argv" "podman --default-mounts-file=/dev/null run --rm -it --userns=keep-id --env-host=false -e HOME=/home/dev --cap-drop=ALL --network=none -e A -v /a:/a --detach-keys= -w /w img t -- cmd arg " \
  "$(la_builder run)"
assert_eq "builder: session keeps the isolation flags" "podman --default-mounts-file=/dev/null run -d --rm --name s --label l=1 --userns=keep-id --env-host=false -e HOME=/home/dev --cap-drop=ALL --network=none -e A -v /a:/a -w /w img t -- bash -l /h cmd arg " \
  "$(la_builder session)"
assert_eq "builder: unknown mode refused" "2" "$(la_builder other >/dev/null 2>&1; echo $?)"

if [ "$la_test_standalone" = 1 ]; then t_summary; fi
