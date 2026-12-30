#!/usr/bin/env bash
# WARN: SILOAI_TEST_UPDATE_VM_TRACE=1 rewrites the fixtures from the current silo-vm.sh; review the diff before committing.

vx_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  vx_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

vx_fix="$T_HERE/fixtures/vm-trace"
# WHY: the fixtures name the amd64 QEMU and disks; the stubbed launches are the same code on arm64.
if [ "$(siloai_arch)" != amd64 ]; then
  skip "vm trace: silo-vm.sh characterization" "fixtures are recorded on amd64"
else
vx="$(mktemp -d)"; T_TMP+=("$vx"); vx="$(cd "$vx" && pwd -P)"
vx_arch="$(siloai_arch)"
mkdir -p "$vx/bin" "$vx/dist" "$vx/home/.ssh" "$vx/home/.claude" "$vx/work" "$vx/log" "$vx/state" "$vx/tmp"
: > "$vx/dist/siloai-debian-bootable-$vx_arch.qcow2"
printf 'fake-private\n' > "$vx/home/.ssh/id_ed25519"; printf 'ssh-ed25519 AAAAfake vx\n' > "$vx/home/.ssh/id_ed25519.pub"
printf '{}\n' > "$vx/home/.claude/settings.json"
# WHY: one log file per tool, appended by a foreground call, so the record order does not depend on scheduling.
vx_logger() {
  printf '#!/usr/bin/env bash\n{ printf %%s %s; printf " %%q" "$@"; printf "\\n"; } >> "$VMT_LOG/%s"\nprintenv FILE_TOKEN KR_TOKEN >> "$VMT_LOG/leak.%s" || true\n%s\n' \
    "$1" "$1" "$1" "$2" > "$vx/bin/$1"
  chmod +x "$vx/bin/$1"
}
vx_logger qemu-img 'for a; do last="$a"; done; : > "$last"; dirname "$last" >> "$VMT_DIRS"'
vx_logger virt-customize 'exit 0'
vx_logger virtiofsd 'for a; do case "$a" in --socket-path=*) s="${a#--socket-path=}" ;; esac; done
exec -a "$0" python3 -c "import socket,sys,time; x=socket.socket(socket.AF_UNIX); x.bind(sys.argv[1]); time.sleep(60)" "$s"'
for vb in qemu-system-x86_64 qemu-system-aarch64; do
  vx_logger "$vb" 'for a; do case "$a" in -qmp) python3 "$VMT_QMP_FAKE" "$@" ;; esac; done
exec -a "$0" python3 -c "import time; time.sleep(60)" "$@"'
done
vx_logger ssh 'for a; do last="$a"; done
case "$last" in *"tmux has-session"*) exit "${VMT_HAS_SESSION:-1}" ;; esac
exit 0'
vx_logger scp 'prev=""; for a; do src="$prev"; prev="$a"; done; sed "s/=.*/=…/" "$src" >> "$VMT_LOG/scp.env"
cp "$src" "$VMT_LOG/scp.raw"; stat -c %a "$src" > "$VMT_LOG/scp.mode"'
fake_runtime "$vx/bin/gh" "exit 1"
for vx_c in podman docker; do fake_runtime "$vx/bin/$vx_c" "exit 1"; done
export VMT_QMP_FAKE="$T_HERE/fixtures/qmp_fake.py"

vx_proj="$vx/proj"; mkdir -p "$vx_proj/.silo" "$vx_proj/w"
printf '%s\n' 'version: 1' 'workspace: cwd' 'variants:' '  offline: {harden: true, network: none}' \
  > "$vx_proj/.silo/silo.yaml"
chmod 600 "$vx_proj/.silo/silo.yaml"

vx_cfg() { printf '%s\n' "$@" > "$vx/cfg.toml"; chmod 600 "$vx/cfg.toml"; }
vx_launch() {
  local dir="$1" vars=() rc=0
  shift
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do vars+=( "$1" ); shift; done
  shift
  rm -rf "$vx/log"; mkdir -p "$vx/log"
  (cd "$dir" && env -i HOME="$vx/home" PATH="$vx/bin:/usr/bin:/bin" TMPDIR="$vx/tmp" XDG_STATE_HOME="$vx/state" \
    VMT_LOG="$vx/log" VMT_DIRS="$vx/dirs" VMT_QMP_FAKE="$VMT_QMP_FAKE" SILOAI_CONFIG="$vx/cfg.toml" SILOAI_DIST="$vx/dist" \
    SILOAI_IMAGE=siloai-debian:latest SILOAI_QEMU_ACCEL=tcg SILOAI_RUNTIME=podman SILOAI_VM_POWEROFF_WAIT=1 \
    ${vars[@]+"${vars[@]}"} timeout 60 bash "$REPO/silo-vm.sh" "$@" </dev/null >"$vx/log/stdout" 2>"$vx/log/stderr") || rc=$?
  VX_RC=$rc
}
vx_record() {
  local f
  printf 'rc=%s\n' "$VX_RC"
  for f in stdout stderr qemu-img virt-customize virtiofsd qemu-system-x86_64 qemu-system-aarch64 ssh scp scp.env qmp; do
    [ -s "$vx/log/$f" ] || continue
    printf -- '--- %s\n' "$f"; cat "$vx/log/$f"
  done
  for f in "$vx/state/siloai/vms/"*.json; do
    [ -e "$f" ] || continue
    printf -- '--- registry\n'
    jq -S '.qemu_pid = "@PID@" | .ssh_port = "@PORT@" | .started = "@TIME@" | .helper_pids |= gsub("[0-9]+"; "@PID@")
      | .vfsd_pid |= gsub("[0-9]+"; "@PID@")' "$f" 2>&1 || cat "$f"
  done
}
vx_norm() {
  sed -E -e "s#$vx#@ROOT@#g" -e "s#$REPO#@REPO@#g" \
    -e 's#/tmp/siloai-vm\.[A-Za-z0-9]{6}#@TMP@#g' -e 's#/vm-[a-z0-9_]{8}/#/vm-@RAND@/#g' \
    -e 's#(127\.0\.0\.1:|-p |-P |\(ssh port |port )[0-9]{2,5}#\1@PORT@#g' \
    -e 's#\.silovmenv\.[0-9]+#.silovmenv.@PID@#g' -e 's#[0-9a-f]{64}#@HASH@#g' -e 's#[0-9a-f]{32}#@NONCE@#g' \
    -e 's#[0-9a-f]{12}#@KEY@#g' -e 's#mem,size=[0-9]+M#mem,size=@MEM@M#g'
}
vx_case() {
  local name="$1" want got
  shift
  vx_launch "$@"
  want="$vx_fix/$name.txt"; got="$(vx_record | vx_norm)"
  if [ "${SILOAI_TEST_UPDATE_VM_TRACE:-0}" = 1 ]; then
    mkdir -p "$vx_fix"; printf '%s\n' "$got" > "$want"; ok "vm trace: $name (fixture written)"; return
  fi
  if [ ! -f "$want" ]; then fail "vm trace: $name" "no fixture $want"; return; fi
  if [ "$got" = "$(cat "$want")" ]; then ok "vm trace: $name"
  else fail "vm trace: $name" "differs from fixture: $(diff <(printf '%s\n' "$got") "$want" | sed -n '1,8p' | tr '\n' ' ')"; fi
}
# WHY: independent of the registry under test, which may be unreadable; every fake runs with argv[0] in $vx/bin, and
# only a directory of silo-vm.sh's own /tmp/siloai-vm.XXXXXX form is removed.
vx_stop_sessions() {
  local d
  pkill -f "^$vx/bin/" 2>/dev/null
  if [ -f "$vx/dirs" ]; then
    while IFS= read -r d; do
      [[ "$d" =~ ^/tmp/siloai-vm\.[A-Za-z0-9]{6}$ ]] && [ -d "$d" ] && rm -rf "$d"
    done < "$vx/dirs"
    : > "$vx/dirs"
  fi
  rm -f "$vx/state/siloai/vms/"*.json
  return 0
}

E=( SILOAI_VM_EXEC=true SILOAI_ENV=OPENAI_BASE_URL OPENAI_BASE_URL='http://localhost:4000/v1?key=K' )
vx_cfg '[defaults]' 'data_profile = "legacy"' 'persist = "never"'
vx_case legacy-virtiofs-exec   "$vx/work" "${E[@]}" SILOAI_VM_SHARE=virtiofs -- claude
vx_case legacy-9p-exec         "$vx/work" "${E[@]}" SILOAI_VM_SHARE=9p -- claude --x 'two words'
vx_case legacy-isolated-exec   "$vx/work" "${E[@]}" SILOAI_VM_SHARE=virtiofs -- --isolated -- claude
vx_case legacy-interactive     "$vx/work" SILOAI_VM_SHARE=virtiofs -- claude
vx_case legacy-shell           "$vx/work" SILOAI_VM_SHARE=9p -- shell
vx_case legacy-print           "$vx/work" SILOAI_VM_SHARE=virtiofs -- --print pi hi
vx_case legacy-qemu-args       "$vx/work" SILOAI_VM_EXEC=true SILOAI_VM_SHARE=virtiofs SILOAI_VM_MEM=1024 SILOAI_VM_CPUS=3 -- claude
vx_cfg '[defaults]' 'data_profile = "scoped"' 'data_env = "OPENAI_BASE_URL"'
vx_case scoped-virtiofs-exec   "$vx/work" "${E[@]}" SILOAI_VM_SHARE=virtiofs -- claude
vx_cfg '[defaults]' 'data_profile = "scoped"' 'data_env = "OPENAI_BASE_URL"' 'data_harden = true'
vx_case scoped-hardened-exec   "$vx/work" "${E[@]}" SILOAI_VM_SHARE=virtiofs -- claude
vx_case scoped-hardened-9p     "$vx/work" "${E[@]}" SILOAI_VM_SHARE=9p -- claude
vx_cfg '[defaults]' 'persist = "never"'
vx_case project-virtiofs-exec  "$vx_proj/w" "${E[@]}" SILOAI_VM_SHARE=virtiofs -- claude
vx_case project-9p-exec        "$vx_proj/w" "${E[@]}" SILOAI_VM_SHARE=9p -- claude
vx_case project-offline-exec   "$vx_proj/w" "${E[@]}" SILOAI_VM_SHARE=virtiofs -- --variant offline claude
# data_env_file and data_keyring (ticket-215): the values travel only in the 0600 file sent over scp
printf '%s\n' 'FILE_TOKEN=vm-file-secret-AAA' > "$vx/home/secrets.env"; chmod 600 "$vx/home/secrets.env"
fake_runtime "$vx/bin/secret-tool" 'printf "vm-kr-secret-BBB\n"'
vx_cfg '[defaults]' 'data_profile = "scoped"' 'data_env_file = "~/secrets.env"' 'data_keyring = "KR_TOKEN=service:vm"'
vx_launch "$vx/work" SILOAI_VM_EXEC=true SILOAI_VM_SHARE=virtiofs -- claude
assert_eq       "vm secrets: launch exits 0" "0" "$VX_RC"
assert_contains "vm secrets: the file value is in the transferred env file" "$(cat "$vx/log/scp.raw" 2>/dev/null)" "vm-file-secret-AAA"
assert_contains "vm secrets: the keyring value is in the transferred env file" "$(cat "$vx/log/scp.raw" 2>/dev/null)" "vm-kr-secret-BBB"
assert_eq       "vm secrets: the transferred file is 0600" "600" "$(cat "$vx/log/scp.mode" 2>/dev/null)"
assert_eq       "vm secrets: qemu, virtiofsd, ssh and scp never inherit a value" "" "$(cat "$vx"/log/leak.* 2>/dev/null)"
vx_all="$(cat "$vx"/log/qemu-system-x86_64 "$vx"/log/qemu-system-aarch64 "$vx"/log/virtiofsd "$vx"/log/ssh "$vx"/log/scp "$vx"/log/stdout "$vx"/log/stderr 2>/dev/null)"
assert_absent   "vm secrets: no value on a process argv or in the output (file)" "$vx_all" "vm-file-secret-AAA"
assert_absent   "vm secrets: no value on a process argv or in the output (keyring)" "$vx_all" "vm-kr-secret-BBB"
vx_launch "$vx/work" SILOAI_DRYRUN=1 -- claude
assert_contains "vm secrets: dry run lists names and sources" "$(cat "$vx/log/stdout" "$vx/log/stderr")" "secret grants: FILE_TOKEN(file) KR_TOKEN(keyring)"
assert_absent   "vm secrets: dry run prints no value" "$(cat "$vx/log/stdout" "$vx/log/stderr")" "secret-AAA"
vx_cfg '[defaults]' 'data_profile = "scoped"' 'data_env_file = "~/secrets.env"'
vx_launch "$vx/work" SILOAI_VM_EXEC=true SILOAI_VM_SHARE=virtiofs -- --isolated -- claude
assert_absent   "vm secrets: the isolated tier sends no value" "$(cat "$vx/log/scp.raw" 2>/dev/null)" "vm-file-secret-AAA"
rm -f "$vx/home/secrets.env" "$vx/bin/secret-tool"
mkdir -p "$vx/ldist/in"
python3 -c 'import sys; from pathlib import Path; d=Path(sys.argv[1])
(d/"boot.ext4").write_bytes(bytes(1 << 20)); (d/"l0.erofs").write_bytes(b"L" * 4096)
(d/"vmlinuz").write_bytes(b"K" * 2048); (d/"initrd.img").write_bytes(b"I" * 4096)' "$vx/ldist/in"
"$REPO/dist/silo-core" layered_disk assemble --out "$vx/ldist/siloai-debian-bootable-$vx_arch.layered" \
  --boot-fs "$vx/ldist/in/boot.ext4" --kernel "$vx/ldist/in/vmlinuz" --initrd "$vx/ldist/in/initrd.img" \
  --arch "$vx_arch" --cmdline "root=PARTLABEL=silo-boot ro console=ttyS0 silo.layers=1" \
  --layer "sha256:$(printf 'a%.0s' {1..64})=$vx/ldist/in/l0.erofs" >/dev/null
vx_cfg '[defaults]' 'data_profile = "scoped"' 'data_env = "OPENAI_BASE_URL"' 'data_harden = true'
vx_case layered-hardened-exec  "$vx/work" "${E[@]}" SILOAI_DIST="$vx/ldist" SILOAI_VM_SHARE=virtiofs -- claude
vx_cfg '[defaults]' 'data_profile = "legacy"' 'persist = "never"'
vx_case layered-legacy-exec    "$vx/work" "${E[@]}" SILOAI_DIST="$vx/ldist" SILOAI_VM_SHARE=virtiofs -- claude
vx_cfg '[defaults]' 'data_profile = "legacy"' 'persist = "always"'
vx_case persist-keep           "$vx/work" "${E[@]}" SILOAI_VM_SHARE=virtiofs SILOAI_VM_EXEC_KEEP=1 -- claude
vx_case persist-reconnect-exec "$vx/work" SILOAI_VM_EXEC=true SILOAI_VM_SHARE=virtiofs -- claude
vx_stop_sessions
vx_case persist-interactive-detach "$vx/work" SILOAI_VM_SHARE=virtiofs VMT_HAS_SESSION=0 -- claude
vx_stop_sessions
vx_cfg '[defaults]' 'data_profile = "legacy"' 'persist = "always"'
vx_odd="$vx/odd\"dir\\x"; mkdir -p "$vx_odd"
vx_launch "$vx_odd" "${E[@]}" SILOAI_VM_SHARE=virtiofs SILOAI_VM_EXEC_KEEP=1 -- claude
vx_reg="$(ls "$vx/state/siloai/vms/"*.json 2>/dev/null | sed -n '1p')"
assert_eq       "registry: a launch from a path with a quote and a backslash exits 0" "0" "$VX_RC"
assert_eq       "registry: the entry is JSON with the exact project path" "$vx_odd" "$(jq -r .project "${vx_reg:-/nonexistent}" 2>&1)"
vx_launch "$vx_odd" SILOAI_VM_EXEC=true SILOAI_VM_SHARE=virtiofs -- claude
assert_contains "registry: the session in that path is reconnected" "$(cat "$vx/log/stderr")" "reconnecting to live"
vx_stop_sessions
mkdir -p "$vx/jqfail"
printf '#!/bin/sh\ncase "$*" in *"--argjson qemu_pid"*) exit 5 ;; esac\nexec %s "$@"\n' "$(command -v jq)" > "$vx/jqfail/jq"
chmod +x "$vx/jqfail/jq"
vx_launch "$vx/work" "${E[@]}" SILOAI_VM_SHARE=virtiofs SILOAI_VM_EXEC_KEEP=1 PATH="$vx/jqfail:$vx/bin:/usr/bin:/bin" -- claude
assert_eq       "registry: an entry that cannot be serialised exits 2" "2" "$VX_RC"
assert_contains "registry: the failure is reported" "$(cat "$vx/log/stderr")" "could not record the session in the registry"
assert_eq       "registry: no entry is written" "" "$(ls "$vx/state/siloai/vms/" 2>/dev/null)"
assert          "registry: the unregistered QEMU is stopped" bash -c '! pgrep -f "^$1/bin/qemu-system-" >/dev/null' _ "$vx"
vx_stop_sessions
fi

if [ "$vx_test_standalone" = 1 ]; then t_summary; fi
