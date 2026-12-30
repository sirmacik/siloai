#!/usr/bin/env bash
# 49-podman-remote.sh — podman machine (a REMOTE podman client) on the project paths (ticket-122), offline.
# The stub rejects the local-only options --default-mounts-file and --env-host exactly as the remote client
# does ("unknown flag", exit 125). Launch and the browser sidecar argv must avoid them,
# and the machine's containers.conf/mounts.conf check must refuse a machine that adds mounts or host env.
pr_root="$(mktemp -d)"; T_TMP+=("$pr_root"); pr_root="$(cd "$pr_root" && pwd -P)"
pr_bin="$pr_root/bin"; mkdir -p "$pr_bin" "$pr_root/host" \
  "$pr_root/vms/podman-machine-default/etc/containers" \
  "$pr_root/vms/podman-machine-default/home/core/.config/containers" \
  "$pr_root/vms/other-vm/etc/containers" \
  "$pr_root/vms/other-vm/home/core/.config/containers" \
  "$pr_root/vms/other-vm/root/.config/containers"
cat > "$pr_bin/podman" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$pr_root/calls"
for a in "\$@"; do
  case "\$a" in --default-mounts-file*|--env-host*) echo "Error: unknown flag: \${a%%=*}" >&2; exit 125 ;; esac
done
case "\$1" in
  system)
    if [ "\$2 \$3" = "connection list" ]; then
      [ -z "\${PR_CONN_FAIL:-}" ] || exit 1
      dflt=true; [ -z "\${PR_DEFAULT_IS_EXT:-}" ] || dflt=false
      printf 'podman-machine-default\tunix:///stub.sock\t%s\n' "\$dflt"
      printf 'other-vm\tssh://core@127.0.0.1:2222/run/user/501/podman/podman.sock\tfalse\n'
      printf 'other-vm-root\tssh://root@127.0.0.1:2222/run/podman/podman.sock\tfalse\n'
      printf 'ext-host\tssh://ops@example.com/run/podman/podman.sock\t%s\n' "\${PR_DEFAULT_IS_EXT:-false}"
      exit 0
    fi ;;
  machine)
    case "\$2" in
      list)
        [ -z "\${PR_CONN_FAIL:-}" ] || exit 1
        printf 'podman-machine-default\nother-vm\n'
        exit 0 ;;
      ssh)
        [ -z "\${PR_SSH_FAIL:-}" ] || exit 255
        shift 2
        ssh_user=""
        while [ \$# -gt 0 ]; do
          case "\$1" in
            --username) ssh_user="\$2"; shift 2 ;;
            --) shift; break ;;
            *) break ;;
          esac
        done
        vm="podman-machine-default"
        case "\${1:-}" in
          podman-machine-default|other-vm) vm="\$1"; shift ;;
        esac
        echo "SSH_TARGET \$vm user=\${ssh_user:-core}" >> "$pr_root/calls"
        vm_root="$pr_root/vms/\$vm"
        vm_home="\$vm_root/home/core"; [ "\$ssh_user" != root ] || vm_home="\$vm_root/root"
        # Mirror podman pkg/machine/ssh.go: arguments are joined with spaces into one SSH command string,
        # which breaks unquoted multiline \`sh -c '...'\` scripts while preserving \`sh -s\` stdin scripts.
        joined="\$*"
        sed -E "s@(^|[[:space:]])(/usr/share/containers|/etc/containers|/root/\\.config/containers)@\\1\$vm_root\\2@g" \
          | env -i HOME="\$vm_home" PATH="$PATH" sh -c "\$joined"
        exit \$? ;;
    esac ;;
  image) case "\$*" in *io.siloai.distro*) echo tumbleweed ;; *) echo sha256:stub ;; esac ;;
  volume) case "\$2" in inspect) [ -f "$pr_root/vol" ] && cat "$pr_root/vol" || exit 1 ;; create) echo "\$4" > "$pr_root/vol" ;; esac ;;
  run) echo "RAN \$*" ;;
esac
exit 0
STUB
chmod +x "$pr_bin/podman"
pr_tree="$pr_root/tree"; mkdir -p "$pr_tree/.silo" "$pr_tree/w"
printf 'version: 1\nname: remote\nworkspace: cwd\n' > "$pr_tree/.silo/silo.yaml"; chmod 600 "$pr_tree/.silo/silo.yaml"
# The remote client is selected the way a connection does it: CONTAINER_HOST (macOS needs nothing; see below).
pr_run() { : > "$pr_root/calls"; (cd "$pr_tree/w" && env -u SILOAI_DATA_PROFILE -u SILOAI_PODMAN_REMOTE -u SILOAI_PODMAN_REMOTE_CHECKED \
  -u CONTAINER_CONNECTION HOME="$pr_root/host" PATH="$pr_bin:$PATH" SILOAI_RUNTIME=podman CONTAINER_HOST=unix:///stub.sock "$@" </dev/null 2>&1); }

# Confirm the stub models Podman's argument flattening: `sh -c '...'` loses quoting and drops its inline script
flat_out="$(printf '' | "$pr_bin/podman" machine ssh -- podman-machine-default sh -c 'echo FIRST; echo CHECKED' 2>&1 || true)"
assert_absent   "transport model: flattened sh -c drops multiword script arg" "$flat_out" "FIRST"

# remote: the launch reaches `run` without the local-only flags, after the machine check
out="$(pr_run "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: project launch exits 0" "0" "$rc"
assert_contains "remote: the container is run" "$out" "RAN run --rm"
assert_absent   "remote: no --default-mounts-file" "$(cat "$pr_root/calls")" "--default-mounts-file"
assert_absent   "remote: no --env-host" "$(cat "$pr_root/calls")" "--env-host"
assert_contains "remote: the machine configuration was checked" "$(cat "$pr_root/calls")" "machine ssh"
assert_contains "remote: resolved default machine checked" "$(cat "$pr_root/calls")" "SSH_TARGET podman-machine-default"
assert_contains "remote: keep-id kept" "$out" "--userns=keep-id:uid=1000,gid=1000"
assert_contains "remote: private network kept" "$out" "--network=private"

# mounts.conf with non-existent source is skipped cleanly (Fedora default); existing source is refused
printf '/nonexistent/rhel/secrets:/run/secrets\n' > "$pr_root/vms/podman-machine-default/etc/containers/mounts.conf"
out="$(pr_run "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: nonexistent mounts.conf source allowed (exit 0)" "0" "$rc"
touch "$pr_root/mount-src"
printf '%s:/mnt/secret\n' "$pr_root/mount-src" > "$pr_root/vms/podman-machine-default/etc/containers/mounts.conf"
out="$(pr_run "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: existing mounts.conf source refused (exit 2)" "2" "$rc"
assert_contains "remote: mounts.conf finding named" "$out" "the machine adds to every container:"
rm -f "$pr_root/vms/podman-machine-default/etc/containers/mounts.conf"

# a machine that adds host env or mounts, or one that cannot be read, is refused before `run`
printf 'env_host = true\n' > "$pr_root/vms/podman-machine-default/etc/containers/containers.conf"
out="$(pr_run "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: machine with env_host=true refused (exit 2)" "2" "$rc"
assert_contains "remote: refusal names the entry" "$out" "the machine adds to every container:"
assert_contains "remote: refusal names env_host conf" "$out" "/etc/containers/containers.conf: env_host = true"
assert_absent   "remote: refused launch runs nothing" "$(cat "$pr_root/calls")" "run --rm"
rm -f "$pr_root/vms/podman-machine-default/etc/containers/containers.conf"

# unreadable config (dangling symlink triggers even as root) fails closed
ln -s /nonexistent/containers.conf "$pr_root/vms/podman-machine-default/etc/containers/containers.conf"
out="$(pr_run "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: unreadable config file refused (exit 2)" "2" "$rc"
assert_contains "remote: unreadable file reported" "$out" "unreadable configuration in machine:"
assert_contains "remote: unreadable refusal mentions trust override" "$out" "SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1"
rm -f "$pr_root/vms/podman-machine-default/etc/containers/containers.conf"

out="$(pr_run env PR_SSH_FAIL=1 "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: unreadable machine configuration refused (exit 2)" "2" "$rc"
assert_contains "remote: refusal says how to proceed" "$out" "SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1"
out="$(pr_run env PR_SSH_FAIL=1 SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1 "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: a hand-verified configuration may be trusted explicitly" "0" "$rc"

# engine selection: clean default VM must NOT approve a dirty selected VM or an unknown remote engine
printf 'mounts = ["/host:/mnt"]\n' > "$pr_root/vms/other-vm/etc/containers/containers.conf"
out="$(pr_run env -u CONTAINER_HOST CONTAINER_CONNECTION=other-vm "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: dirty VM via CONTAINER_CONNECTION refused (exit 2)" "2" "$rc"
assert_contains "remote: checked selected other-vm" "$(cat "$pr_root/calls")" "SSH_TARGET other-vm user=core"
assert_contains "remote: reports mounts entry from other-vm" "$out" 'mounts = ["/host:/mnt"]'
out="$(pr_run env CONTAINER_HOST='ssh://core@127.0.0.1:2222/run/user/501/podman/podman.sock' "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: dirty VM via matching CONTAINER_HOST URI refused (exit 2)" "2" "$rc"
rm -f "$pr_root/vms/other-vm/etc/containers/containers.conf"

printf 'env_host = true\n' > "$pr_root/vms/other-vm/root/.config/containers/containers.conf"
out="$(pr_run env -u CONTAINER_HOST CONTAINER_CONNECTION=other-vm-root "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: dirty rootful VM connection refused (exit 2)" "2" "$rc"
assert_contains "remote: rootful connection checked with --username root" "$(cat "$pr_root/calls")" "SSH_TARGET other-vm user=root"
rm -f "$pr_root/vms/other-vm/root/.config/containers/containers.conf"

out="$(pr_run env -u CONTAINER_HOST CONTAINER_CONNECTION=other-vm-root "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: clean rootful VM connection allowed (exit 0)" "0" "$rc"

out="$(pr_run env CONTAINER_HOST='ssh://ops@unverified/run/podman.sock' "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: unknown CONTAINER_HOST URI refused (exit 2)" "2" "$rc"
assert_contains "remote: unknown URI refusal explains trust override" "$out" "SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1"
out="$(pr_run env CONTAINER_HOST='ssh://ops@unverified/run/podman.sock' SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1 "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: unknown CONTAINER_HOST allowed when explicitly trusted" "0" "$rc"
out="$(pr_run env -u CONTAINER_HOST CONTAINER_CONNECTION=ext-host "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: non-machine CONTAINER_CONNECTION refused (exit 2)" "2" "$rc"
out="$(pr_run env -u CONTAINER_HOST PR_DEFAULT_IS_EXT=1 SILOAI_PODMAN_REMOTE=1 "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: non-machine default connection refused (exit 2)" "2" "$rc"
# ticket-159: an ad-hoc scoped or isolated launch gets the same machine check; explicit legacy (either tier) does not
pr_adhoc="$pr_root/adhoc"; mkdir -p "$pr_adhoc"
pr_adhoc_run() { : > "$pr_root/calls"; (cd "$pr_adhoc" && env -u SILOAI_DATA_PROFILE -u SILOAI_PODMAN_REMOTE -u SILOAI_PODMAN_REMOTE_CHECKED \
  -u CONTAINER_CONNECTION HOME="$pr_root/host" PATH="$pr_bin:$PATH" SILOAI_RUNTIME=podman CONTAINER_HOST=unix:///stub.sock "$@" </dev/null 2>&1); }
printf 'env_host = true\n' > "$pr_root/vms/podman-machine-default/etc/containers/containers.conf"
out="$(pr_adhoc_run "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: default scoped launch on a machine with env_host=true refused (exit 2)" "2" "$rc"
assert_contains "remote: scoped refusal names the entry" "$out" "/etc/containers/containers.conf: env_host = true"
out="$(pr_adhoc_run "$REPO/run.sh" --isolated -- claude)"; rc=$?
assert_eq       "remote: isolated launch on a machine with env_host=true refused (exit 2)" "2" "$rc"
out="$(pr_adhoc_run env SILOAI_DATA_PROFILE=legacy "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: explicit legacy launch keeps runtime defaults (exit 0)" "0" "$rc"
assert_absent   "remote: explicit legacy launch does not check the machine" "$(cat "$pr_root/calls")" "machine ssh"
out="$(pr_adhoc_run env SILOAI_DATA_PROFILE=legacy "$REPO/run.sh" --isolated -- claude)"; rc=$?
assert_eq       "remote: explicit legacy isolated launch keeps runtime defaults (exit 0)" "0" "$rc"
assert_absent   "remote: explicit legacy isolated launch does not check the machine" "$(cat "$pr_root/calls")" "machine ssh"
rm -f "$pr_root/vms/podman-machine-default/etc/containers/containers.conf"
out="$(pr_adhoc_run "$REPO/run.sh" claude)"; rc=$?
assert_eq       "remote: default scoped launch on a clean machine runs (exit 0)" "0" "$rc"
assert_contains "remote: scoped launch checked the machine" "$(cat "$pr_root/calls")" "machine ssh"
assert_absent   "remote: scoped launch passes no local-only flags" "$(cat "$pr_root/calls")" "-host=false"

# local podman keeps both flags
out="$(pr_run env SILOAI_PODMAN_REMOTE=0 SILOAI_DRYRUN=1 "$REPO/run.sh" claude)"
assert_contains "local: --default-mounts-file kept" "$out" "podman --default-mounts-file=/dev/null run --rm"
assert_contains "local: --env-host=false kept" "$out" "--env-host=false"
out="$(pr_run env -u CONTAINER_HOST SILOAI_DRYRUN=1 "$REPO/run.sh" claude)"
assert_contains "local: no CONTAINER_HOST on Linux -> local flags" "$out" "--env-host=false"
pr_un="$pr_root/uname"; mkdir -p "$pr_un"
fake_uname "$pr_un" -s Darwin
assert "remote: macOS is always a remote podman client" \
  bash -c 'PATH="$1:$PATH"; unset CONTAINER_HOST CONTAINER_CONNECTION SILOAI_PODMAN_REMOTE; . "$2/lib/common.sh"; siloai_podman_remote podman' _ "$pr_un" "$REPO"
