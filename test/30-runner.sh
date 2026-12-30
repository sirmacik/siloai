#!/usr/bin/env bash
# 30-runner.sh — offline runner/grammar/config/tier/wrapper checks (no podman).

# agent registry (lib/agents.sh)
for pair in c:claude cx:codex a:antigravity agy:antigravity \
            v:vibe va:vibe-acp s:shell shell:shell vibe-acp:vibe-acp claude:claude pi:pi; do
  assert_eq "registry: ${pair%%:*} -> ${pair##*:}" "${pair##*:}" "$(agent_resolve "${pair%%:*}" 2>/dev/null)"
done
# ticket-143: crush, kilo and opencode (and their letters) are no longer agents
for t in crush kilo opencode cr k o; do
  assert "registry: $t is not an agent" bash -c '! agent_resolve "$1" >/dev/null 2>&1' x "$t"
done
assert_eq "registry: the agent list" "claude codex antigravity vibe vibe-acp pi" "${SILOAI_AGENTS[*]}"

core_fixture="$(mktemp -d)"; T_TMP+=("$core_fixture")
mkdir -p "$core_fixture/tree/"{core,dist,lib}
ln -s tree "$core_fixture/checkout"
cp "$REPO/core/CONTRACT" "$core_fixture/tree/core/CONTRACT"
core_fixture_call() (
  HERE="$REPO"
  . "$HERE/lib/launch.sh"
  HERE="$core_fixture/checkout"
  OSTYPE=linux-gnu HOSTTYPE=x86_64 siloai_core data_policy 2>&1
)
touch "$core_fixture/tree/dist/test.qcow2"
assert_contains "core: VM artifacts alone require the Go helper" "$(core_fixture_call)" "no tree-local silo-core"
printf '#!/bin/sh\necho dist-helper\n' > "$core_fixture/tree/dist/silo-core"
chmod +x "$core_fixture/tree/dist/silo-core"
cp "$REPO/core/CONTRACT" "$core_fixture/tree/dist/silo-core.contract"
assert_eq "core: a symlink to the checkout still uses its dist binary" "dist-helper" "$(core_fixture_call)"
mv "$core_fixture/tree/dist" "$core_fixture/linked-dist"
ln -s ../linked-dist "$core_fixture/tree/dist"
core_output="$(core_fixture_call)"
assert_contains "core: a symlinked dist directory is rejected" "$core_output" "no tree-local silo-core"
assert_contains "core: a rejected candidate warns" "$core_output" "siloai_core_build .."
mkdir -p "$core_fixture/linked-bin/linux-amd64"
cp -p "$core_fixture/linked-dist/"silo-core{,.contract} "$core_fixture/linked-bin/linux-amd64/"
ln -s ../linked-bin "$core_fixture/tree/bin"
assert_contains "core: a symlinked bin directory is rejected" "$(core_fixture_call)" "no tree-local silo-core"
rm "$core_fixture/tree/bin"
mkdir "$core_fixture/tree/bin"
ln -s ../../linked-bin/linux-amd64 "$core_fixture/tree/bin/linux-amd64"
assert_contains "core: a symlinked platform directory is rejected" "$(core_fixture_call)" "no tree-local silo-core"
rm "$core_fixture/tree/bin/linux-amd64"
cp -R "$core_fixture/linked-bin/linux-amd64" "$core_fixture/tree/bin/"
assert_eq "core: a matching packaged binary is used" "dist-helper" "$(core_fixture_call)"

printf '8\n' > "$core_fixture/tree/bin/linux-amd64/silo-core.contract"
assert_contains "core: contract mismatch includes build instructions" "$(core_fixture_call)" "siloai_core_build .."
assert_eq "core: missing matching helper exits 2" "2" "$(core_fixture_call >/dev/null; echo "$?")"

for core_helper in auth_clone browser project_image state_store seed_disk layered_disk vm_browser_bridge home_snapshot project_home data_policy diagnostics project_snapshot workspace llm_mounts vm_wait; do
  for core_flag in -h --help; do
    core_output="$("$REPO/dist/silo-core" "$core_helper" "$core_flag" 2>&1)"; core_rc=$?
    assert_eq "core: $core_helper $core_flag exits successfully" "0" "$core_rc"
    assert_contains "core: $core_helper $core_flag prints usage" "$core_output" "usage: silo-core $core_helper"
  done
done
assert_contains "silo: browser help bypasses runtime selection" \
  "$(SILOAI_RUNTIME=container "$REPO/silo" browser status --help 2>&1)" "usage: silo-core browser"

# silo dispatch grammar
assert_contains "silo: c -> run.sh claude"         "$(dr_silo c)"       "run.sh claude"
assert_contains "silo: vm c -> silo-vm.sh claude"  "$(dr_silo vm c)"    "silo-vm.sh claude"
x_v="$(dr_silo x v)"
assert_contains "silo: x v passes --isolated"      "$x_v" "run.sh --isolated -- vibe"
assert_absent   "silo: x v exports no tier variable" "$x_v" "SILOAI_ISOLATED"
x_vm_cx="$(dr_silo x vm cx)"
assert_contains "silo: x vm cx passes --isolated"  "$x_vm_cx" "silo-vm.sh --isolated -- codex"

sv_git="$(git -C "$REPO" describe --tags --always --dirty 2>/dev/null)"
sv_out="$("$REPO/silo" --version 2>&1)"; sv_rc=$?
assert_eq "version: --version in a checkout prints the Git revision" "0|siloai $sv_git" "$sv_rc|$sv_out"
assert_eq "version: -V equals --version" "$sv_out" "$("$REPO/silo" -V 2>&1)"
assert_eq "version: --version ignores an invalid runtime" "siloai $sv_git" "$(SILOAI_RUNTIME=container "$REPO/silo" --version 2>&1)"
sv="$(mktemp -d)"; T_TMP+=("$sv"); mkdir -p "$sv/siloai/src/siloai"
cp -p "$REPO/silo" "$sv/siloai/src/siloai/" && cp -R "$REPO/lib" "$sv/siloai/src/siloai/lib"
# WHY: an enclosing repository that does not track this silo must not be reported as the pack's revision.
git -C "$sv" init -q && git -C "$sv" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m outer
assert_eq "version: a pack without PACK-INFO.json inside another Git tree is unknown" "siloai unknown" "$("$sv/siloai/src/siloai/silo" --version 2>&1)"
printf '{"profile": "base", "epoch": 1}\n' > "$sv/siloai/PACK-INFO.json"
assert_eq "version: PACK-INFO.json without a version is unknown" "siloai unknown" "$("$sv/siloai/src/siloai/silo" --version 2>&1)"
printf '{"profile": "base", "version": "1.2.3-rc.1"}\n' > "$sv/siloai/PACK-INFO.json"
sv_out="$("$sv/siloai/src/siloai/silo" --version 2>&1)"; sv_rc=$?
assert_eq "version: the pack root PACK-INFO.json version is printed" "0|siloai 1.2.3-rc.1" "$sv_rc|$sv_out"
mv "$sv/siloai/PACK-INFO.json" "$sv/siloai/src/PACK-INFO.json"
assert_eq "version: a PACK-INFO.json one level up is read too" "siloai 1.2.3-rc.1" "$("$sv/siloai/src/siloai/silo" -V 2>&1)"
# ticket-173: PACK-INFO.json is read with jq, not python3; a python3 stub first on PATH must stay unused.
mkdir -p "$sv/nopy" && printf '#!/bin/sh\n: > "%s/python3-called"\nexit 97\n' "$sv" > "$sv/nopy/python3" && chmod +x "$sv/nopy/python3"
assert_eq "version: PACK-INFO.json is read without python3" "siloai 1.2.3-rc.1|absent" \
  "$(PATH="$sv/nopy:$PATH" "$sv/siloai/src/siloai/silo" -V 2>&1)|$([ -e "$sv/python3-called" ] && echo called || echo absent)"
printf '{"profile": "base", "version": 7}\n' > "$sv/siloai/src/PACK-INFO.json"
assert_eq "version: a non-string PACK-INFO.json version is unknown" "siloai unknown" "$("$sv/siloai/src/siloai/silo" -V 2>&1)"
printf '["not", "an", "object"]\n' > "$sv/siloai/src/PACK-INFO.json"
assert_eq "version: a non-object PACK-INFO.json is unknown" "siloai unknown" "$("$sv/siloai/src/siloai/silo" -V 2>&1)"
printf '{"version": "1.0",\n' > "$sv/siloai/src/PACK-INFO.json"
assert_eq "version: a malformed PACK-INFO.json is unknown" "siloai unknown" "$("$sv/siloai/src/siloai/silo" -V 2>&1)"
printf '{"version": "1.0"}\n{"version": "2.0"}\n' > "$sv/siloai/src/PACK-INFO.json"
assert_eq "version: a PACK-INFO.json of several documents is unknown" "siloai unknown" "$("$sv/siloai/src/siloai/silo" -V 2>&1)"
printf '{"version": "1.0"} trailing\n' > "$sv/siloai/src/PACK-INFO.json"
assert_eq "version: a PACK-INFO.json with trailing data is unknown" "siloai unknown" "$("$sv/siloai/src/siloai/silo" -V 2>&1)"
# WHY: the pack root file is read first; each rejected root document must fall through to the one up
# (a reader that took the first document or the part before trailing data would print 1.0 instead).
printf '{"version": "0.9"}\n' > "$sv/siloai/src/PACK-INFO.json"
for sv_root in '{"version": "1.0"}\n{"version": "2.0"}\n' '{"version": "1.0"} trailing\n' '{"version": "1.0",\n'; do
  printf '%b' "$sv_root" > "$sv/siloai/PACK-INFO.json"
  assert_eq "version: a rejected pack root PACK-INFO.json ($(head -c 22 "$sv/siloai/PACK-INFO.json" | tr '\n' ' ')) falls through to the one up" \
    "siloai 0.9" "$("$sv/siloai/src/siloai/silo" -V 2>&1)"
done
sn="$(mktemp -d)"; T_TMP+=("$sn"); mkdir -p "$sn/vendor/tools/siloai"
cp -p "$REPO/silo" "$sn/vendor/tools/siloai/" && cp -R "$REPO/lib" "$sn/vendor/tools/siloai/lib"
git -C "$sn" init -q && git -C "$sn" add -A && git -C "$sn" -c user.name=t -c user.email=t@example.invalid commit -q -m nested
assert_eq "version: a source checkout nested deep in a Git tree prints that revision" \
  "siloai $(git -C "$sn" describe --tags --always --dirty)" "$("$sn/vendor/tools/siloai/silo" --version 2>&1)"

# tier behaviour (isolated mounts nothing)
iso="$(SILOAI_DRYRUN=1 SILOAI_ISOLATED=1 "$REPO/run.sh" claude 2>&1)"
assert_eq "isolated: --isolated equals SILOAI_ISOLATED=1" "$iso" "$(SILOAI_DRYRUN=1 "$REPO/run.sh" --isolated -- claude 2>&1)"
assert_absent   "isolated_no_leak: no bind mounts" "$iso" " -v "
assert_contains "isolated: cap-drop"               "$iso" "--cap-drop=ALL"
assert_contains "isolated: workdir /home/dev"      "$iso" "-w /home/dev"
assert_absent   "isolated: keeps SELinux labels"    "$iso" "label=disable"
normal="$(dr_run claude)"
assert_contains "normal: mounts \$PWD"             "$normal" "-v $PWD:"
assert_contains "normal: Podman permits home binds under SELinux" "$normal" "--security-opt label=disable"
# llm mounts: Stow links accepted only via the approved llm_roots (negative cases in security-data.py)
assert "llm mounts: resolver policy tests" python3 "$REPO/test/security-data.py" LlmPolicyTests

# env passthrough + localhost rewrite: secrets forwarded by NAME, value off the argv
ep="$(SILOAI_DRYRUN=1 ANTHROPIC_AUTH_TOKEN=tok123 ANTHROPIC_BASE_URL=http://localhost:9999 "$REPO/run.sh" claude 2>&1)"
assert_contains "env_passthrough: token forwarded by name" "$ep" "ANTHROPIC_AUTH_TOKEN"
assert_absent   "env_passthrough: token value OFF the argv" "$ep" "tok123"
assert_contains "env_passthrough: localhost rewrite"  "$ep" "host.containers.internal"
assert_contains "env_passthrough: legacy URL forwarded by name" "$ep" "-e ANTHROPIC_BASE_URL "
assert_absent   "env_passthrough: legacy URL value OFF the argv" "$ep" "localhost:9999"
assert_contains "env_passthrough: add-host"           "$ep" "--add-host=host.containers.internal:host-gateway"

# no_secret_xtrace: the secret VALUE never appears in dryrun/debug
nsx="$(SILOAI_DRYRUN=1 ANTHROPIC_AUTH_TOKEN=SUPERSECRET123 "$REPO/run.sh" claude 2>&1)"
assert_absent   "no_secret_xtrace: value absent" "$nsx" "SUPERSECRET123"
assert_contains "no_secret_xtrace: name present" "$nsx" "ANTHROPIC_AUTH_TOKEN"

# cred_mounts: sensitive creds default :ro; mount_creds = ro|rw|none
th="$(mktemp -d)"; T_TMP+=("$th"); mkdir -p "$th/.aws" "$th/.azure" "$th/.ssh" "$th/.config/gh"; : > "$th/.gitconfig"
cmr="$(HOME="$th" SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)"
assert_contains "cred_mounts: .aws :ro"       "$cmr" "/.aws:/home/dev/.aws:ro"
assert_contains "cred_mounts: .ssh :ro"       "$cmr" "/.ssh:/home/dev/.ssh:ro"
assert_contains "cred_mounts: .config/gh :ro" "$cmr" "/.config/gh:/home/dev/.config/gh:ro"
assert_contains "cred_mounts: .gitconfig :ro" "$cmr" "/.gitconfig:/home/dev/.gitconfig:ro"
mk_cfg <<'EOF'
[defaults]
mount_creds = "none"
EOF
cmn="$(HOME="$th" SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)"
assert_absent "cred_mounts none: .ssh absent" "$cmn" "/.ssh:"
assert_absent "cred_mounts none: .aws absent" "$cmn" "/.aws:"
clr_cfg
mk_cfg <<'EOF'
[defaults]
mount_creds = "rw"
EOF
cmw="$(HOME="$th" SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)"
assert_contains "cred_mounts rw: .ssh mounted" "$cmw" "/.ssh:/home/dev/.ssh"
assert_absent   "cred_mounts rw: .ssh not :ro" "$cmw" "/.ssh:/home/dev/.ssh:ro"
clr_cfg

# WHY: legacy mounts $PWD read-write, so $HOME, its ancestors and private dirs must be refused.
lwg_rc=0; lwg="$(cd "$th" && HOME="$th" SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)" || lwg_rc=$?
assert_eq       "legacy_workspace_guard: \$HOME refused" "2" "$lwg_rc"
assert_contains "legacy_workspace_guard: \$HOME names the host home" "$lwg" "contains the host home $th"
assert_contains "legacy_workspace_guard: remediation" "$lwg" "silo x <agent>"
assert_absent   "legacy_workspace_guard: \$HOME never mounted" "$lwg" "-v $th:$th"
lwg_rc=0; lwg="$(cd "$th/.ssh" && HOME="$th" SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)" || lwg_rc=$?
assert_eq       "legacy_workspace_guard: ~/.ssh refused" "2" "$lwg_rc"
assert_contains "legacy_workspace_guard: ~/.ssh is private" "$lwg" "inside the private host directory $th/.ssh"
mkdir -p "$th/proj"
lwg_rc=0; lwg="$(cd "$th/proj" && HOME="$th" SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)" || lwg_rc=$?
assert_eq       "legacy_workspace_guard: a project under \$HOME is allowed" "0" "$lwg_rc"
assert_contains "legacy_workspace_guard: project mounted" "$lwg" "$th/proj:$th/proj"
lwg_rc=0; lwg="$(cd "$th" && HOME="$th" SILOAI_DRYRUN=1 "$REPO/run.sh" --isolated -- claude 2>&1)" || lwg_rc=$?
assert_eq       "legacy_workspace_guard: isolated (no workspace mount) is allowed in \$HOME" "0" "$lwg_rc"
lwg_rc=0; lwg="$("$REPO/dist/silo-core" data_policy --home "$th" --project /home --agent claude 2>&1 >/dev/null)" || lwg_rc=$?
assert_eq       "scoped_guest_home_guard: a workspace containing /home/dev is refused" "2" "$lwg_rc"
assert_contains "scoped_guest_home_guard: names the workspace" "$lwg" "workspace /home shadows the managed guest home /home/dev"
assert_contains "scoped_guest_home_guard: remediation" "$lwg" "or use: silo x <agent>"

# localhost_anchored_rewrite: URL host rewritten, path substring left intact
lar="$(siloai_rewrite_host 'http://localhost:8080/x/localhost-cache' host.containers.internal)"
assert_eq       "localhost_anchored_rewrite: host rewritten, path kept" "http://host.containers.internal:8080/x/localhost-cache" "$lar"
lar="$(SILOAI_DRYRUN=1 ANTHROPIC_BASE_URL='http://localhost:8080/x/localhost-cache' "$REPO/run.sh" claude 2>&1)"
assert_absent   "localhost_anchored_rewrite: value off the argv" "$lar" "localhost-cache"

# granted *URL* names in the scoped and project profiles: rewritten to the gateway, still forwarded by name
ur="$(mktemp -d)"; T_TMP+=("$ur"); ur="$(cd "$ur" && pwd -P)"
mkdir -p "$ur/bin" "$ur/home" "$ur/proj" "$ur/tree/.silo" "$ur/tree/w"
cat > "$ur/bin/podman" <<EOF
#!/bin/sh
[ "\$1" != info ] || echo 'true v2'
case " \$* " in *" run "*) printf '%s\n' "URL=\${OPENAI_BASE_URL:-}" "ARGS=\$*" > $(printf %q "$ur/seen") ;; esac
exit 0
EOF
chmod +x "$ur/bin/podman"
printf 'version: 1\nvariants:\n  nonet: {harden: true, network: none}\n' > "$ur/tree/.silo/silo.yaml"; chmod 600 "$ur/tree/.silo/silo.yaml"
git -c init.defaultBranch=main -C "$ur/tree/w" init -q
mk_cfg <<'EOF'
[defaults]
data_env = "OPENAI_BASE_URL"
EOF
ur_run() {
  local dir="$1"; shift; rm -f "$ur/seen"
  (cd "$dir" && env -u SILOAI_DATA_PROFILE HOME="$ur/home" XDG_STATE_HOME="$ur/state" PATH="$ur/bin:$PATH" \
     SILOAI_RUNTIME=podman SILOAI_PODMAN_REMOTE=0 SILOAI_IMAGE=siloai-debian:latest \
     OPENAI_BASE_URL='http://localhost:4000/v1?key=SYNTHETIC_URL_KEY' "$@" "$REPO/run.sh" claude </dev/null >/dev/null 2>"$ur/err")
  cat "$ur/seen" 2>/dev/null
}
for urp in legacy scoped project; do
  case "$urp" in
    legacy) urs="$(ur_run "$ur/proj" SILOAI_DATA_PROFILE=legacy SILOAI_ENV=OPENAI_BASE_URL)" ;;
    scoped) urs="$(ur_run "$ur/proj" SILOAI_DATA_PROFILE=scoped)" ;;
    *)      urs="$(ur_run "$ur/tree/w")" ;;
  esac
  assert_contains "url_rewrite $urp: granted URL rewritten to the gateway" "$urs" "URL=http://host.containers.internal:4000/v1?key=SYNTHETIC_URL_KEY"
  assert_contains "url_rewrite $urp: forwarded by name" "$urs" "-e OPENAI_BASE_URL "
  assert_absent   "url_rewrite $urp: URL value off the argv" "$(printf '%s\n' "$urs" | grep '^ARGS=')" "SYNTHETIC_URL_KEY"
  assert_contains "url_rewrite $urp: add-host" "$urs" "--add-host=host.containers.internal:host-gateway"
done
urs="$(ur_run "$ur/tree/w" SILOAI_VARIANT=nonet)"
assert_contains "url_rewrite project network: none: still rewritten" "$urs" "URL=http://host.containers.internal:4000/"
assert_absent   "url_rewrite project network: none: no add-host" "$urs" "--add-host"
clr_cfg

# silo-vm.sh env transfer with a stubbed boot (fake qemu, virt-customize, virtiofsd, ssh, scp): *URL* is
# rewritten to 10.0.2.2 in every profile; scoped grants travel only in the scp'd file, hardened or not.
vt="$ur/vm"; mkdir -p "$vt/bin" "$vt/dist" "$vt/home" "$vt/proj" "$vt/log"
: > "$vt/dist/siloai-debian-bootable-$(siloai_arch).qcow2"
for vb in qemu-system-x86_64 qemu-system-aarch64; do printf '#!/bin/sh\nexec sleep 30\n' > "$vt/bin/$vb"; done
printf '#!/bin/sh\nexit 0\n' > "$vt/bin/virt-customize"
printf '#!/bin/sh\nexit 1\n' > "$vt/bin/gh"   # WHY: the host gh token must never land in the fake env file
printf '#!/bin/sh\nfor a; do last="$a"; done; : > "$last"\n' > "$vt/bin/qemu-img"
cat > "$vt/bin/virtiofsd" <<'EOF'
#!/bin/sh
for a; do case "$a" in --socket-path=*) s="${a#--socket-path=}" ;; esac; done
exec python3 -c 'import socket,sys,time; x=socket.socket(socket.AF_UNIX); x.bind(sys.argv[1]); time.sleep(30)' "$s"
EOF
printf '#!/bin/sh\nfor a; do last="$a"; done\n[ "$last" = true ] || printf "%%s\\n" "$last" >> "$VMT_LOG/ssh"\nexit 0\n' > "$vt/bin/ssh"
printf '#!/bin/sh\nprev=""; for a; do src="$prev"; prev="$a"; done\ncp "$src" "$VMT_LOG/vmenv"\n' > "$vt/bin/scp"
chmod +x "$vt/bin/"*
vt_run() {
  rm -f "$vt/log/"*
  (cd "$vt/proj" && env -u SILOAI_DATA_PROFILE PATH="$vt/bin:$PATH" VMT_LOG="$vt/log" HOME="$vt/home" \
     SILOAI_DIST="$vt/dist" SILOAI_IMAGE=siloai-debian:latest SILOAI_VM_EXEC=true SILOAI_QEMU_ACCEL=tcg \
     SILOAI_VM_SHARE=virtiofs OPENAI_BASE_URL='http://localhost:4000/v1?key=SYNTHETIC_VM_KEY' "$@" \
     timeout 60 "$REPO/silo-vm.sh" claude </dev/null >/dev/null 2>"$vt/log/err")
}
mk_cfg <<'EOF'
[defaults]
data_profile = "legacy"
persist = "never"
EOF
vt_run SILOAI_ENV=OPENAI_BASE_URL; vt_rc=$?
assert_eq       "vm env legacy: exit 0" "0" "$vt_rc"
assert_contains "vm env legacy: URL rewritten in the env file" "$(cat "$vt/log/vmenv" 2>/dev/null)" "export OPENAI_BASE_URL=http://10.0.2.2:4000/v1"
assert_absent   "vm env legacy: URL value off the ssh command" "$(cat "$vt/log/ssh" 2>/dev/null)" "SYNTHETIC_VM_KEY"
assert_contains "vm env legacy: optional env file sourced by the guest" "$(cat "$vt/log/ssh" 2>/dev/null)" "--env-file /home/dev/.silovmenv --command"
assert_contains "vm env legacy: launched through the guest launcher" "$(cat "$vt/log/ssh" 2>/dev/null)" "exec /opt/siloai/bin/silo-vm-run "
for vh in false true; do
  mk_cfg <<EOF
[defaults]
data_profile = "scoped"
data_env = "OPENAI_BASE_URL"
data_harden = $vh
EOF
  vt_run; vt_rc=$?
  assert_eq       "vm env scoped harden=$vh: exit 0" "0" "$vt_rc"
  assert_contains "vm env scoped harden=$vh: URL rewritten in the env file" "$(cat "$vt/log/vmenv" 2>/dev/null)" "export OPENAI_BASE_URL=http://10.0.2.2:4000/v1"
  assert_absent   "vm env scoped harden=$vh: URL value off the ssh command" "$(cat "$vt/log/ssh" 2>/dev/null)" "SYNTHETIC_VM_KEY"
done
assert_contains "vm env scoped hardened: required env file of the control user" "$(cat "$vt/log/ssh" 2>/dev/null)" \
  "--env-file /var/lib/siloai-control/.silovmenv --env-required --harden --preserve "
assert_contains "vm env scoped hardened: granted name preserved through sudo" "$(cat "$vt/log/ssh" 2>/dev/null)" 'LLM_USER_PATH\,OPENAI_BASE_URL '

# ticket-130: a layered launch boots -kernel/-initrd directly and ships its setup on a read-only seed disk; no
# libguestfs tool runs, and a hardened scoped launch keeps its secrets off the seed disk and every argv.
vt_mklayered() {   # <dist> <arch> <console>
  local d="$1/siloai-debian-bootable-$2.layered"
  mkdir -p "$1/in"
  python3 -c 'import sys; from pathlib import Path; d=Path(sys.argv[1])
(d/"boot.ext4").write_bytes(bytes(1 << 20)); (d/"l0.erofs").write_bytes(b"L" * 4096)
(d/"vmlinuz").write_bytes(b"K" * 2048); (d/"initrd.img").write_bytes(b"I" * 4096)' "$1/in"
  "$REPO/dist/silo-core" layered_disk assemble --out "$d" --boot-fs "$1/in/boot.ext4" --kernel "$1/in/vmlinuz" \
    --initrd "$1/in/initrd.img" --arch "$2" --cmdline "root=PARTLABEL=silo-boot ro console=$3 silo.layers=1" \
    --layer "sha256:$(printf 'a%.0s' {1..64})=$1/in/l0.erofs" >/dev/null
}
vt_mklayered "$vt/ldist" "$(siloai_arch)" ttyS0
mkdir -p "$vt/binl"
for gb in guestfish virt-customize virt-make-fs guestmount; do
  printf '#!/bin/sh\necho "%s $*" >> "$VMT_LOG/guestfs"\nexit 1\n' "$gb" > "$vt/binl/$gb"
done
for vb in qemu-system-x86_64 qemu-system-aarch64; do
  cat > "$vt/binl/$vb" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$VMT_LOG/qemu"
for a; do case "$a" in file=*/seed.img,*) f="${a#file=}"; f="${f%%,*}"; cp "$f" "$VMT_LOG/seed.copy"; stat -c %a "$f" > "$VMT_LOG/seed.mode" ;; esac; done
python3 "$VMT_QMP_FAKE" "$@"
exec sleep 30
EOF
done
export VMT_QMP_FAKE="$REPO/test/fixtures/qmp_fake.py"
chmod +x "$vt/binl/"*
mk_cfg <<'EOF'
[defaults]
data_profile = "scoped"
data_env = "OPENAI_BASE_URL"
data_harden = true
EOF
vt_run SILOAI_DIST="$vt/ldist" PATH="$vt/binl:$vt/bin:$PATH"; vt_rc=$?
vt_q="$(cat "$vt/log/qemu" 2>/dev/null)"
assert_eq       "vm layered hardened: exit 0" "0" "$vt_rc"
assert          "vm layered hardened: no libguestfs tool runs" test ! -e "$vt/log/guestfs"
assert_contains "vm layered hardened: direct kernel boot" "$vt_q" "-kernel $(cd "$vt/ldist" && pwd -P)/siloai-debian-bootable-$(siloai_arch).layered/vmlinuz -initrd "
assert_contains "vm layered hardened: seed flag on the kernel command line" "$vt_q" "silo.layers=1 silo.seed=1"
assert_contains "vm layered hardened: seed disk read-only" "$vt_q" "format=raw,if=none,id=seed0,readonly=on"
assert_eq       "vm layered hardened: seed disk written 0600" "600" "$(cat "$vt/log/seed.mode" 2>/dev/null)"
assert_contains "vm layered hardened: the seed device holding the host key is hot-unplugged" "$(cat "$vt/log/qmp" 2>/dev/null)" '"execute": "device_del", "arguments": {"id": "seed0dev"}'
vt_seed="$("$REPO/dist/silo-core" seed_disk list "$vt/log/seed.copy" 2>&1; tar -xOf "$vt/log/seed.copy" seed.sh 2>&1)"
assert_contains "vm layered hardened: per-launch host key on the seed disk, root-only" "$vt_seed" "-rw------- 0:0 files/2/ssh_host_ed25519_key"
assert_contains "vm layered hardened: control user created by seed.sh" "$vt_seed" "useradd\\ --system"
assert_absent   "vm layered hardened: granted secret not on the seed disk" "$(tar -xOf "$vt/log/seed.copy" 2>/dev/null | tr -d '\0')" "SYNTHETIC_VM_KEY"
assert_absent   "vm layered hardened: granted secret not on the QEMU argv" "$vt_q" "SYNTHETIC_VM_KEY"
assert_contains "vm layered hardened: secret still travels in the scp'd env file" "$(cat "$vt/log/vmenv" 2>/dev/null)" "SYNTHETIC_VM_KEY"
assert_contains "vm layered hardened: required env file of the control user" "$(cat "$vt/log/ssh" 2>/dev/null)" \
  "--env-file /var/lib/siloai-control/.silovmenv --env-required --harden"
mk_cfg <<'EOF'
[defaults]
data_profile = "legacy"
persist = "never"
EOF
vt_run SILOAI_DIST="$vt/ldist" PATH="$vt/binl:$vt/bin:$PATH" SILOAI_ISOLATED=1; vt_rc=$?
assert_eq       "vm layered isolated: exit 0" "0" "$vt_rc"
assert_absent   "vm layered isolated: no env file sent" "$(cat "$vt/log/ssh" 2>/dev/null)" "--env-file"
assert_absent   "vm layered isolated: no share" "$(cat "$vt/log/qemu" 2>/dev/null)" "tag=workdir"

# arm64 layered: QEMU virt boots the kernel directly, without UEFI firmware (uname stubbed to aarch64)
vt_mklayered "$vt/adist" arm64 ttyAMA0
mkdir -p "$vt/binarm"; cp "$vt/binl/"* "$vt/binarm/"
printf '#!/bin/sh\n[ "$1" = -m ] && { echo aarch64; exit 0; }\nexec /usr/bin/uname "$@"\n' > "$vt/binarm/uname"
chmod +x "$vt/binarm/uname"
vt_a="$(cd "$vt/proj" && PATH="$vt/binarm:$PATH" SILOAI_DRYRUN=1 SILOAI_DIST="$vt/adist" SILOAI_IMAGE=siloai-debian:latest \
  SILOAI_TEST_FHS_SHARE="$vt/nofw" "$REPO/silo-vm.sh" claude 2>&1)"
assert_contains "vm layered arm64 dry-run: direct boot planned" "$vt_a" "boot=direct -kernel "
assert_contains "vm layered arm64 dry-run: arm64 serial console" "$vt_a" "console=ttyAMA0 silo.layers=1 silo.seed=1"
assert_absent   "vm layered arm64 dry-run: no UEFI firmware lookup" "$vt_a" "uefi code="
vt_run SILOAI_DIST="$vt/adist" PATH="$vt/binarm:$vt/bin:$PATH" SILOAI_TEST_FHS_SHARE="$vt/nofw"; vt_rc=$?
vt_q="$(cat "$vt/log/qemu" 2>/dev/null)"
assert_eq       "vm layered arm64: exit 0 without UEFI firmware" "0" "$vt_rc"
assert_contains "vm layered arm64: QEMU virt machine" "$vt_q" "-machine virt "
assert_absent   "vm layered arm64: no pflash firmware" "$vt_q" "pflash"
assert_absent   "vm layered arm64: no -bios firmware" "$vt_q" "-bios"
assert_contains "vm layered arm64: arm64 kernel booted directly" "$vt_q" "siloai-debian-bootable-arm64.layered/vmlinuz"
assert_contains "vm layered arm64: the seed sits behind a hotplug-capable root port" "$vt_q" \
  "-device pcie-root-port,id=seedport,chassis=1 -drive "
assert_contains "vm layered arm64: the seed device is on that root port" "$vt_q" "id=seed0dev,serial=siloseed,bus=seedport "
assert          "vm layered arm64: no libguestfs tool runs" test ! -e "$vt/log/guestfs"
if [ "$(siloai_arch)" = amd64 ]; then
  cp -R "$vt/adist/siloai-debian-bootable-arm64.layered" "$vt/adist/siloai-debian-bootable-amd64.layered"
  vt_rc=0; (cd "$vt/proj" && SILOAI_DRYRUN=1 SILOAI_DIST="$vt/adist" SILOAI_IMAGE=siloai-debian:latest \
    "$REPO/silo-vm.sh" claude >/dev/null 2>"$vt/log/err") || vt_rc=$?
  assert_eq       "vm layered: an arm64 image under the amd64 name is refused" "1" "$vt_rc"
  assert_contains "vm layered: the refusal says rebuild" "$(cat "$vt/log/err")" "incomplete or changed"
fi
assert_absent   "silo-vm.sh: no libguestfs requirement on the layered path" "$(grep -n 'have guestfish' "$REPO/silo-vm.sh" "$REPO"/lib/vm-*.sh)" "guestfish"
unset -f vt_mklayered
clr_cfg

# A-F7/A-F4: a non-zero guest rc must not end silo-vm.sh under set -e before the keep/poweroff decision, and a
# kept VM must not leave the host copy of the secret env file behind.
mkdir -p "$vt/bin7"; cp "$vt/bin/"* "$vt/bin7/"
printf '#!/bin/sh\nfor a; do last="$a"; done\ncase "$last" in *silo-vm-run*) exit "${VMT_SSH_RC:-0}" ;; esac\nexit 0\n' > "$vt/bin7/ssh"
chmod +x "$vt/bin7/ssh"
vt7_run() {
  rm -f "$vt/log/"*
  (cd "$vt/proj" && env -u SILOAI_DATA_PROFILE PATH="$vt/bin7:$PATH" VMT_LOG="$vt/log" HOME="$vt/home" XDG_STATE_HOME="$vt/state" \
     SILOAI_DIST="$vt/dist" SILOAI_IMAGE=siloai-debian:latest SILOAI_VM_EXEC=false SILOAI_QEMU_ACCEL=tcg \
     SILOAI_VM_SHARE=virtiofs SILOAI_ENV=OPENAI_BASE_URL OPENAI_BASE_URL='http://localhost:4000/v1' VMT_SSH_RC=3 "$@" \
     timeout 60 "$REPO/silo-vm.sh" claude </dev/null >/dev/null 2>"$vt/log/err")
}
mk_cfg <<'EOF'
[defaults]
data_profile = "legacy"
persist = "always"
EOF
vt7_run SILOAI_VM_EXEC_KEEP=1; vt_rc=$?
assert_eq       "vm exec keep: guest rc is returned" "3" "$vt_rc"
assert_contains "vm exec keep: a failing guest command still keeps the VM" "$(cat "$vt/log/err")" "VM left running"
vt_reg="$(ls "$vt/state/siloai/vms/"*.json 2>/dev/null | sed -n '1p')"
vt_dir="$( [ -n "$vt_reg" ] && dirname "$(siloai_reg_get "$vt_reg" overlay)")"
assert          "vm exec keep: the session is registered" test -n "$vt_dir"
assert          "vm exec keep: no host copy of the secret env file" test ! -e "${vt_dir:-/nonexistent}/vmenv"
[ -z "$vt_reg" ] || XDG_STATE_HOME="$vt/state" siloai_vm_stop_file "$vt_reg" >/dev/null
[ -z "$vt_dir" ] || pkill -f "$vt_dir/" 2>/dev/null
[ -z "$vt_dir" ] || rm -rf "$vt_dir"
vt7_run SILOAI_VM_EXEC_KEEP=0; vt_rc=$?
assert_eq       "vm exec poweroff: guest rc is returned" "3" "$vt_rc"
assert_contains "vm exec poweroff: a failing guest command still reports the poweroff" "$(cat "$vt/log/err")" "VM powered off"
clr_cfg

# A-F7 round 2: an interactive ssh failure is returned when the session did not detach, on a fresh launch and on
# a reconnect; a detach keeps the VM and exits 0. The fake qemu keeps a qemu argv so the registry trusts it.
mkdir -p "$vt/bin8"; cp "$vt/bin/"* "$vt/bin8/"
for vb in qemu-system-x86_64 qemu-system-aarch64; do
  printf '#!/usr/bin/env bash\nexec -a "$0" python3 -c "import time; time.sleep(120)" "$@"\n' > "$vt/bin8/$vb"
done
# WHY: the fake qemu is a script that execs its sleeper under the qemu argv; the registry (siloai_vm_pid_is) only
# trusts that post-exec argv, so the fake ssh reports the guest ready once a process of this bin directory runs
# under it, as a real guest answers ssh only after QEMU booted it.
cat > "$vt/bin8/ssh" <<'SSH'
#!/bin/sh
for a; do last="$a"; done
if [ "$last" = true ]; then
  d="$(cd "$(dirname "$0")" && pwd)"; i=0
  until pgrep -f "^$d/qemu-system-" >/dev/null 2>&1; do
    [ "$i" -lt 200 ] || exit 255
    sleep 0.05; i=$((i + 1))
  done
fi
for a; do [ "$a" = -t ] && exit "${VMT_SSH_T_RC:-0}"; done
case "$last" in *"tmux has-session"*) exit "${VMT_HAS_SESSION:-1}" ;; *poweroff*) exit "${VMT_POWEROFF_RC:-0}" ;; esac
exit 0
SSH
chmod +x "$vt/bin8/"*
mkdir -p "$vt/proj8"
mk_cfg <<'EOF'
[defaults]
data_profile = "legacy"
persist = "always"
EOF
vt8_run() {
  (cd "$vt/proj8" && env -u SILOAI_DATA_PROFILE -u SILOAI_VM_EXEC PATH="$vt/bin8:$PATH" VMT_LOG="$vt/log" HOME="$vt/home" \
     XDG_STATE_HOME="$vt/state8" SILOAI_DIST="$vt/dist" SILOAI_IMAGE=siloai-debian:latest SILOAI_QEMU_ACCEL=tcg \
     SILOAI_VM_SHARE=virtiofs SILOAI_VM_POWEROFF_WAIT=1 "$@" timeout 60 "$REPO/silo-vm.sh" claude </dev/null >/dev/null 2>"$vt/log/err8")
}
vt8_reg() { ls "$vt/state8/siloai/vms/"*.json 2>/dev/null | sed -n '1p'; }
vt8_run VMT_SSH_T_RC=7 VMT_HAS_SESSION=1; vt_rc=$?
assert_eq       "vm interactive: a failed ssh without a surviving session returns its rc" "7" "$vt_rc"
assert_contains "vm interactive: the failed session is powered off" "$(cat "$vt/log/err8")" "agent exited (ssh rc=7)"
assert_eq       "vm interactive: the failed session leaves no registry entry" "" "$(vt8_reg)"
vt8_run VMT_SSH_T_RC=0 VMT_HAS_SESSION=0; vt_rc=$?
assert_eq       "vm interactive: a detach exits 0" "0" "$vt_rc"
assert_contains "vm interactive: a detach keeps the VM" "$(cat "$vt/log/err8")" "detached — VM left running"
vt8_r="$(vt8_reg)"; vt8_q="$( [ -n "$vt8_r" ] && siloai_reg_get "$vt8_r" qemu_pid)"
assert          "vm interactive: the detached VM is registered as live" bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; siloai_vm_qemu_live "$2"' _ "$REPO" "${vt8_r:-/nonexistent}"
vt8_run VMT_SSH_T_RC=7 VMT_HAS_SESSION=1; vt_rc=$?
assert_contains "vm reconnect: the live VM is reconnected" "$(cat "$vt/log/err8")" "reconnecting to live"
assert_eq       "vm reconnect: a failed ssh without a surviving session returns its rc" "7" "$vt_rc"
assert_contains "vm reconnect: the failed session is powered off" "$(cat "$vt/log/err8")" "agent exited (ssh rc=7)"
assert_eq       "vm reconnect: the failed session's registry entry is dropped" "" "$(vt8_reg)"
assert          "vm reconnect: the entry is dropped only once its QEMU is gone" bash -c '! kill -0 "$1" 2>/dev/null' _ "${vt8_q:-0}"
[ -z "$vt8_q" ] || kill "$vt8_q" 2>/dev/null
[ -z "$vt8_r" ] || rm -rf "$(dirname "$(siloai_reg_get "$vt8_r" overlay 2>/dev/null)")" 2>/dev/null
# WHY: the bin9 QEMU ignores SIGTERM, so it outlives both the failed poweroff and the stop of the verified QEMU.
mkdir -p "$vt/bin9"; cp "$vt/bin8/"* "$vt/bin9/"
for vb in qemu-system-x86_64 qemu-system-aarch64; do
  printf '#!/usr/bin/env bash\nexec -a "$0" python3 -c "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(120)" "$@"\n' > "$vt/bin9/$vb"
done
chmod +x "$vt/bin9/"*
vt9_run() {
  (cd "$vt/proj8" && env -u SILOAI_DATA_PROFILE -u SILOAI_VM_EXEC PATH="$vt/bin9:$PATH" VMT_LOG="$vt/log" HOME="$vt/home" \
     XDG_STATE_HOME="$vt/state9" SILOAI_DIST="$vt/dist" SILOAI_IMAGE=siloai-debian:latest SILOAI_QEMU_ACCEL=tcg \
     SILOAI_VM_SHARE=virtiofs SILOAI_VM_POWEROFF_WAIT=1 "$@" timeout 60 "$REPO/silo-vm.sh" claude </dev/null >/dev/null 2>"$vt/log/err9")
}
vt9_reg() { ls "$vt/state9/siloai/vms/"*.json 2>/dev/null | sed -n '1p'; }
vt9_run VMT_SSH_T_RC=0 VMT_HAS_SESSION=0
vt9_r="$(vt9_reg)"; vt9_q="$( [ -n "$vt9_r" ] && siloai_reg_get "$vt9_r" qemu_pid)"
vt9_o="$( [ -n "$vt9_r" ] && siloai_reg_get "$vt9_r" overlay)"
assert          "vm poweroff failure: the stubborn VM is registered as live" test -n "$vt9_q"
vt9_run VMT_SSH_T_RC=0 VMT_HAS_SESSION=1 VMT_POWEROFF_RC=255; vt_rc=$?
assert_contains "vm poweroff failure: the reconnect tears the session down" "$(cat "$vt/log/err9")" "agent exited (ssh rc=0)"
assert_eq       "vm poweroff failure: a QEMU that will not stop fails the teardown" "2" "$vt_rc"
assert          "vm poweroff failure: the QEMU still runs" kill -0 "${vt9_q:-0}"
assert_eq       "vm poweroff failure: the registry entry is kept" "$vt9_r" "$(vt9_reg)"
assert          "vm poweroff failure: the overlay is kept" test -e "${vt9_o:-/nonexistent}"
assert_contains "vm poweroff failure: the kept session is reported" "$(cat "$vt/log/err9")" "overlay and registry entry are kept"
[ -z "$vt9_q" ] || kill -KILL "$vt9_q" 2>/dev/null
[ -z "$vt9_r" ] || XDG_STATE_HOME="$vt/state9" siloai_vm_stop_file "$vt9_r" >/dev/null 2>&1
[ -z "$vt9_o" ] || rm -rf "$(dirname "$vt9_o")" 2>/dev/null
clr_cfg

# bootable.sh --size on arm64 (stubbed runtime, guestfish and qemu-img): +N adds headroom, N is absolute
bt="$ur/boot"; mkdir -p "$bt/bin" "$bt/dist"
head -c 4194304 /dev/zero > "$bt/rootfs.tar"   # 4 MiB uncompressed rootfs stream
cat > "$bt/bin/podman" <<EOF
#!/bin/sh
case "\$1" in
  create) echo cid ;;
  export) cat $(printf %q "$bt/rootfs.tar") ;;
  run) case " \$* " in
         *" provider-id "*) echo debian-grub ;;
         *" kernel-artifacts "*) printf '/boot/vmlinuz\t/boot/initrd.img\n' ;;
         *" arm64-efi "*) echo EFI ;;
       esac ;;
esac
exit 0
EOF
printf '#!/bin/sh\ncat > %q\n' "$bt/guestfish.in" > "$bt/bin/guestfish"
printf '#!/bin/sh\nexit 0\n' > "$bt/bin/qemu-img"
chmod +x "$bt/bin/"*
bt_disk() {
  rm -f "$bt/guestfish.in"
  PATH="$bt/bin:$PATH" SILOAI_RUNTIME=podman SILOAI_DIST="$bt/dist" SILOAI_IMAGE=siloai-debian:latest \
    "$REPO/bootable.sh" --arch arm64 "$@" >/dev/null 2>"$bt/err"; bt_rc=$?
  sed -n 's/^disk-create .* qcow2 //p' "$bt/guestfish.in" 2>/dev/null
}
assert_eq "bootable arm64: default +2G keeps the 2816 MiB margin" "2820M" "$(bt_disk)"
assert_eq "bootable arm64: --size +6G adds 6 GiB headroom" "6916M" "$(bt_disk --size +6G)"
assert_eq "bootable arm64: --size 20G is an absolute disk size" "20480M" "$(bt_disk --size 20G)"
bt_disk --size 100M >/dev/null
assert_eq       "bootable arm64: --size below the rootfs need exits 2" "2" "$bt_rc"
assert_contains "bootable arm64: --size too small message" "$(cat "$bt/err")" "is below the 772M this rootfs needs"
bt_disk --size huge >/dev/null
assert_eq       "bootable arm64: bad --size exits 2" "2" "$bt_rc"

# qcow2.sh validates the tarball with the compressor rootfs.sh used (pigz when present), not gzip
qt="$ur/qcow"; mkdir -p "$qt/bin" "$qt/dist"
gzip -c "$bt/rootfs.tar" > "$qt/dist/rootfs-amd64.tar.gz"
printf '#!/bin/sh\necho "pigz $*" >> %q\nexit 0\n' "$qt/calls" > "$qt/bin/pigz"
printf '#!/bin/sh\necho "virt-make-fs $*" >> %q\n' "$qt/calls" > "$qt/bin/virt-make-fs"
fake_runtime "$qt/bin/qemu-img"; fake_runtime "$qt/bin/podman"
chmod +x "$qt/bin/"*
PATH="$qt/bin:$PATH" SILOAI_RUNTIME=podman SILOAI_DIST="$qt/dist" SILOAI_IMAGE=siloai-debian:latest \
  "$REPO/qcow2.sh" --arch amd64 >/dev/null 2>&1
assert_contains "qcow2: tarball tested with pigz" "$(cat "$qt/calls" 2>/dev/null)" "pigz -t $qt/dist/rootfs-amd64.tar.gz"
assert_contains "qcow2: disk built after the check" "$(cat "$qt/calls" 2>/dev/null)" "virt-make-fs --partition=gpt"


# base image default — isolate from any real ~/.config/siloai/config.toml (which may set
# layer/image now), so this asserts the shipped BUILT-IN default, not the user's override.
assert_eq "base_default_debian"  "siloai-debian:latest" "$(unset SILOAI_IMAGE; SILOAI_CONFIG=/nonexistent siloai_image)"
assert_eq "SILOAI_IMAGE override" "x:1"                 "$(SILOAI_IMAGE=x:1; siloai_image)"
# config-driven image selection (mirrors the SILOAI_IMAGE/SILOAI_LAYER env vars)
mk_cfg <<'EOF'
[defaults]
layer = "custom"
EOF
assert_contains "config: [defaults].layer=custom -> custom image" "$(unset SILOAI_IMAGE SILOAI_LAYER; siloai_image)" "siloai-custom"
assert_contains "config: env SILOAI_LAYER beats config layer"     "$(unset SILOAI_IMAGE; SILOAI_LAYER=base siloai_image)" "siloai-debian:latest"
clr_cfg
mk_cfg <<'EOF'
[defaults]
image = "pinned:7"
EOF
assert_eq "config: [defaults].image pins exact tag" "pinned:7" "$(unset SILOAI_IMAGE SILOAI_LAYER; siloai_image)"
clr_cfg

# distro targeting
assert_eq "distro: SILOAI_DISTRO=fedora -> base image" "siloai-fedora:latest" "$(unset SILOAI_IMAGE; SILOAI_DISTRO=fedora; SILOAI_LAYER=base; siloai_image)"
assert_eq "distro: SILOAI_DISTRO=tumbleweed -> base image" "siloai-tumbleweed:latest" "$(unset SILOAI_IMAGE; SILOAI_DISTRO=tumbleweed; SILOAI_LAYER=base; siloai_image)"
assert_contains "distro: run.sh honors SILOAI_DISTRO"  "$(unset SILOAI_IMAGE; SILOAI_DISTRO=fedora SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)" "siloai-fedora:latest"
assert_contains "distro: run.sh resolves Tumbleweed image" "$(unset SILOAI_IMAGE; SILOAI_DISTRO=tumbleweed SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)" "siloai-tumbleweed:latest"
assert_contains "distro: silo 'fed' token accepted"    "$(SILOAI_DRYRUN=1 "$REPO/silo" fed c 2>&1)" "run.sh claude"
assert_contains "distro: silo 'tw' token accepted"     "$(SILOAI_DRYRUN=1 "$REPO/silo" tw c 2>&1)" "SILOAI_DISTRO=tumbleweed"
assert_contains "distro: silo canonical Tumbleweed token accepted" "$(SILOAI_DRYRUN=1 "$REPO/silo" tumbleweed c 2>&1)" "SILOAI_DISTRO=tumbleweed"
assert_contains "distro: custom layer -> siloai-custom" "$(unset SILOAI_IMAGE; SILOAI_LAYER=custom; SILOAI_DISTRO=debian; siloai_image)" "siloai-custom"
mk_cfg <<'EOF'
[defaults]
distro = "tumbleweed"
EOF
assert_eq "distro: config [defaults].distro" "siloai-tumbleweed:latest" "$(unset SILOAI_IMAGE SILOAI_DISTRO; SILOAI_LAYER=base; siloai_image)"
assert_contains "distro: silo uses config Tumbleweed" "$(unset SILOAI_DISTRO; SILOAI_DRYRUN=1 "$REPO/silo" c 2>&1)" "SILOAI_DISTRO=tumbleweed"
clr_cfg

bad_distro="$(SILOAI_DISTRO=alpine siloai_distro 2>&1)"; bad_distro_rc=$?
assert_eq "distro: unknown value fails" "2" "$bad_distro_rc"
assert_contains "distro: unknown failure is clear" "$bad_distro" "unsupported distro 'alpine'"
bad_image="$(unset SILOAI_IMAGE; SILOAI_DISTRO=alpine; SILOAI_LAYER=base; siloai_image 2>&1)"; bad_image_rc=$?
assert_eq "distro: unknown image selection fails" "2" "$bad_image_rc"
assert_absent "distro: unknown image never falls back to Debian" "$bad_image" "siloai-debian"
bad_silo="$(SILOAI_DISTRO=alpine SILOAI_DRYRUN=1 "$REPO/silo" c 2>&1)"; bad_silo_rc=$?
assert_eq "distro: silo rejects unknown env value" "2" "$bad_silo_rc"
assert_contains "distro: silo unknown env failure is clear" "$bad_silo" "unsupported distro 'alpine'"
mk_cfg <<'EOF'
[defaults]
distro = "alpine"
EOF
bad_config="$(unset SILOAI_DISTRO SILOAI_IMAGE; SILOAI_LAYER=base; siloai_image 2>&1)"; bad_config_rc=$?
assert_eq "distro: unknown config value fails" "2" "$bad_config_rc"
assert_absent "distro: unknown config never falls back to Debian" "$bad_config" "siloai-debian"
clr_cfg
# ticket-120: custom on every distro; only Debian may fall back to the legacy (Debian) siloai-custom tag.
# SILOAI_RUNTIME=false: a runtime where no image exists.
for d in tumbleweed fedora; do
  assert_eq "distro: custom $d selects siloai-custom-$d, never the legacy Debian tag" "siloai-custom-$d:latest" \
    "$(unset SILOAI_IMAGE; SILOAI_RUNTIME=false SILOAI_DISTRO=$d SILOAI_LAYER=custom siloai_image 2>&1)"
done
assert_eq "distro: custom Debian falls back to the legacy tag when the suffixed one is missing" "siloai-custom:latest" \
  "$(unset SILOAI_IMAGE; SILOAI_RUNTIME=false SILOAI_DISTRO=debian SILOAI_LAYER=custom siloai_image 2>&1)"
assert_contains "distro: silo help exposes only agreed aliases" "$("$REPO/silo" --help)" "Distro tokens: deb/fed/tw"
bad_alias="$(SILOAI_DRYRUN=1 "$REPO/silo" suse c 2>&1)"; bad_alias_rc=$?
assert_eq "distro: unagreed 'suse' alias is rejected" "2" "$bad_alias_rc"
assert "distro: reference config exposes Tumbleweed" grep -q 'debian | fedora | tumbleweed' "$REPO/config/config.toml"
assert_contains "distro: bootstrap help exposes canonical name" "$(bash "$REPO/../../bootstrap.sh" --help)" "--distro tumbleweed"
bad_bootstrap="$(bash "$REPO/../../bootstrap.sh" --distro alpine --no-wrappers 2>&1)"; bad_bootstrap_rc=$?
assert_eq "distro: bootstrap rejects unknown value before build" "2" "$bad_bootstrap_rc"
assert_eq "bootstrap: --runtime container refused before any build" "2" "$(bash "$REPO/../../bootstrap.sh" --runtime container --no-wrappers >/dev/null 2>&1; echo $?)"
assert_eq "bootstrap: --with-custom with --org refused" "2" "$(bash "$REPO/../../bootstrap.sh" --with-custom --org acme --no-wrappers >/dev/null 2>&1; echo $?)"
assert_eq "bootstrap: invalid --org refused" "2" "$(bash "$REPO/../../bootstrap.sh" --org Debian --no-wrappers >/dev/null 2>&1; echo $?)"
assert "distro: bootstrap builds the custom layer for the selected distro" \
  grep -q 'build.sh --distro "$DISTRO" )' "$REPO/../../bootstrap.sh"

# shellcheck source=31-upgrade.sh
. "$REPO/test/31-upgrade.sh"

# multi-runtime
assert_eq "runtime: SILOAI_RUNTIME override" "docker" "$(SILOAI_RUNTIME=docker; siloai_runtime)"
assert_contains "runtime: podman user args" "$(siloai_run_user_args podman)" "--userns=keep-id"
assert_contains "runtime: docker user args" "$(siloai_run_user_args docker)" "--user="
assert_eq "runtime: podman gateway" "host.containers.internal" "$(siloai_host_gateway podman)"
assert_eq "runtime: docker gateway" "host.docker.internal"     "$(siloai_host_gateway docker)"
dk="$(SILOAI_RUNTIME=docker ANTHROPIC_BASE_URL=http://localhost:9 SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)"
assert_contains "runtime: docker run --user"       "$dk" "--user="
assert_contains "runtime: docker run gateway"      "$dk" "host.docker.internal"
assert_absent   "runtime: docker no podman userns" "$dk" "userns=keep-id"
assert_absent   "runtime: docker no podman SELinux override" "$dk" "label=disable"
# Apple container is refused (ticket-122): exit 2 with the documentation anchor, never auto-detected.
APPLE_ANCHOR="docs/docker-and-apple-container.md#apple-container-not-supported-yet"
ct="$(SILOAI_RUNTIME=container SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)"; ct_rc=$?
assert_eq       "runtime: container refused with exit 2" "2" "$ct_rc"
assert_contains "runtime: container refusal names the doc anchor" "$ct" "$APPLE_ANCHOR"
assert_absent   "runtime: container refusal assembles no run" "$ct" "container run"
assert_eq       "runtime: siloai_runtime refuses container" "2" "$(SILOAI_RUNTIME=container siloai_runtime >/dev/null 2>&1; echo $?)"
assert_contains "runtime: silo c with container refused" "$(SILOAI_RUNTIME=container "$REPO/silo" c </dev/null 2>&1)" "$APPLE_ANCHOR"
assert_eq       "runtime: silo build with container refused" "2" "$(cd "$(mktemp -d)" && SILOAI_RUNTIME=container "$REPO/silo" build >/dev/null 2>&1; echo $?)"
rt_stub="$(mktemp -d)"; T_TMP+=("$rt_stub")
printf '#!/bin/sh
exit 0
' > "$rt_stub/container"; chmod +x "$rt_stub/container"
assert          "runtime: container on PATH is never auto-detected" test \
  "$(PATH="$rt_stub:$PATH" bash -c '. "$1/lib/common.sh"; unset SILOAI_RUNTIME; siloai_runtime 2>/dev/null' _ "$REPO")" != container
# [defaults] container_runtime selects the runtime below SILOAI_RUNTIME (not `runtime`, which is container|vm)
mk_cfg <<'EOF2'
[defaults]
container_runtime = "docker"
EOF2
assert_eq "runtime: config container_runtime" "docker" "$(unset SILOAI_RUNTIME; siloai_runtime)"
assert_eq "runtime: SILOAI_RUNTIME wins over container_runtime" "podman" "$(SILOAI_RUNTIME=podman siloai_runtime)"
mk_cfg <<'EOF2'
[defaults]
container_runtime = "container"
EOF2
assert_eq "runtime: config container_runtime=container refused" "2" "$(unset SILOAI_RUNTIME; siloai_runtime >/dev/null 2>&1; echo $?)"
clr_cfg
# Docker Desktop (stubbed `docker info`): --user 1000:1000 instead of the host uid
dd_stub="$(mktemp -d)"; bb_none="$(mktemp -d)"; T_TMP+=("$dd_stub" "$bb_none")
fake_runtime "$bb_none/docker" '[ "$1" = info ] && echo "Ubuntu 24.04"
exit 0'
fake_runtime "$dd_stub/docker" 'case "$1" in info) echo "Docker Desktop" ;; esac
exit 0'
assert_eq       "runtime: docker desktop detected from docker info" "0" "$(env -u SILOAI_DOCKER_DESKTOP bash -c '. "$1/lib/common.sh"; if siloai_docker_desktop "$2/docker"; then echo 0; else echo 1; fi' _ "$REPO" "$dd_stub")"
assert_eq       "runtime: docker engine is not docker desktop" "1" "$(env -u SILOAI_DOCKER_DESKTOP PATH="$bb_none:$PATH" bash -c '. "$1/lib/common.sh"; if siloai_docker_desktop docker; then echo 0; else echo 1; fi' _ "$REPO" 2>/dev/null)"
assert_eq       "runtime: docker desktop user args" "--user=1000:1000" "$(SILOAI_DOCKER_DESKTOP=1 siloai_run_user_args docker)"
assert_eq       "runtime: SILOAI_DOCKER_DESKTOP=0 keeps the host uid" "--user=$(id -u):$(id -g)" "$(SILOAI_DOCKER_DESKTOP=0 siloai_run_user_args docker)"
assert_eq       "runtime: docker desktop tmpfs owner" "uid=1000,gid=1000" "$(SILOAI_DOCKER_DESKTOP=1 siloai_tmpfs_owner docker)"
dd="$(PATH="$dd_stub:$PATH" SILOAI_RUNTIME=docker SILOAI_DRYRUN=1 ANTHROPIC_BASE_URL=http://localhost:9 "$REPO/run.sh" claude 2>&1 </dev/null)"
assert_contains "runtime: docker desktop run --user=1000:1000" "$dd" "docker run --rm -i --user=1000:1000 "
assert_contains "runtime: docker desktop gateway" "$dd" "host.docker.internal"
# SILOAI_DOCKER_CONTEXT becomes DOCKER_CONTEXT for every docker call; an invalid name is refused
assert_eq "runtime: SILOAI_DOCKER_CONTEXT exported" "work-ctx" "$(SILOAI_DOCKER_CONTEXT=work-ctx bash -c '. "$1/lib/common.sh"; printf %s "$DOCKER_CONTEXT"' _ "$REPO")"
assert_eq "runtime: bad SILOAI_DOCKER_CONTEXT refused" "2" "$(SILOAI_DOCKER_CONTEXT='-x;y' bash -c '. "$1/lib/common.sh"' _ "$REPO" >/dev/null 2>&1; echo $?)"
# WHY: each PATH links every host tool except sha256sum and shasum and adds one fake (Python hashlib) that logs
# its call, so the key is checked against a fixed vector with only the selected command present. The material is
# "/|claude|podman|0|debian|nonce1" (PWD is /).
sk="$(mktemp -d)"; T_TMP+=("$sk"); mkdir -p "$sk/tools" "$sk/sum" "$sk/sha"
IFS=: read -ra sk_dirs <<<"$PATH"
for d in "${sk_dirs[@]}"; do for f in "$d"/*; do
  case "${f##*/}" in sha256sum|shasum) continue ;; esac
  [ -x "$f" ] && [ ! -e "$sk/tools/${f##*/}" ] && ln -s "$f" "$sk/tools/${f##*/}"
done; done
sk_fake() {
  cat > "$1" <<EOF
#!/bin/sh
[ "\$*" = "$3" ] || exit 2
echo $2 >> "$sk/calls"
exec python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest() + "  -")'
EOF
  chmod +x "$1"; }
sk_fake "$sk/sum/sha256sum" sha256sum ""
sk_fake "$sk/sha/shasum" shasum "-a 256"
sk_key() { : > "$sk/calls"; (cd / && PATH="$1:$sk/tools" bash -c '. "$1/lib/common.sh"; siloai_session_key claude podman 0 debian nonce1' _ "$REPO"); }
assert_eq "session key: sha256sum-only PATH gives the fixed key" "445251244416" "$(sk_key "$sk/sum")"
assert_eq "session key: sha256sum was the command used" "sha256sum" "$(cat "$sk/calls")"
assert    "session key: the shasum-only PATH has no sha256sum" bash -c '! PATH="$1" command -v sha256sum' _ "$sk/sha:$sk/tools"
assert_eq "session key: shasum-only PATH gives the same fixed key" "445251244416" "$(sk_key "$sk/sha")"
assert_eq "session key: the shasum fallback was used" "shasum" "$(cat "$sk/calls")"
# builder preflight: only the docker driver loads images into the local store
bd_stub="$(mktemp -d)"; T_TMP+=("$bd_stub")
fake_runtime "$bd_stub/docker" '[ "$1 $2" = "buildx inspect" ] && printf "Name:   %s\nDriver: %s\n" "${3:-current}" "${BD_DRIVER:-docker}"
exit 0'
assert_eq       "builder: docker driver accepted" "0" "$(siloai_docker_builder_args "$bd_stub/docker" >/dev/null 2>&1; echo $?)"
assert_eq       "builder: SILOAI_DOCKER_BUILDER -> --builder" "--builder desktop-linux" "$(SILOAI_DOCKER_BUILDER=desktop-linux siloai_docker_builder_args "$bd_stub/docker")"
assert_contains "builder: docker-container driver refused" "$(BD_DRIVER=docker-container siloai_docker_builder_args "$bd_stub/docker" 2>&1)" "SILOAI_DOCKER_BUILDER=desktop-linux"
assert_eq       "builder: refusal exits 2" "2" "$(BD_DRIVER=docker-container siloai_docker_builder_args "$bd_stub/docker" >/dev/null 2>&1; echo $?)"
assert_eq       "builder: bad builder name refused" "2" "$(SILOAI_DOCKER_BUILDER='a b' siloai_docker_builder_args "$bd_stub/docker" >/dev/null 2>&1; echo $?)"
assert_eq       "builder: podman needs no preflight" "" "$(siloai_docker_builder_args podman)"
# organisation layer image name (layer=org)
assert_eq "image: layer=org" "siloai-org-acme-tumbleweed:latest" "$(SILOAI_LAYER=org SILOAI_ORG=acme SILOAI_DISTRO=tumbleweed siloai_image)"
assert_eq "image: layer=org without org exits 2" "2" "$(SILOAI_LAYER=org SILOAI_DISTRO=debian siloai_image >/dev/null 2>&1; echo $?)"
for bad_org in Acme debian a x_y "$(printf 'a%.0s' $(seq 1 40))"; do
  assert_eq "image: org '$bad_org' refused" "2" "$(SILOAI_LAYER=org SILOAI_ORG="$bad_org" SILOAI_DISTRO=debian siloai_image >/dev/null 2>&1; echo $?)"
done
# silo vm on macOS is refused before the VM runner (uname stub)
un_stub="$(mktemp -d)"; T_TMP+=("$un_stub")
fake_uname "$un_stub" -s Darwin
vmd="$(PATH="$un_stub:$PATH" SILOAI_DRYRUN=1 "$REPO/silo" vm c 2>&1)"; vmd_rc=$?
assert_eq       "macos: silo vm refused with exit 2" "2" "$vmd_rc"
assert_contains "macos: silo vm refusal message" "$vmd" "not supported on macOS"

tty_run() { python3 "$T_HERE/pty_run.py" --timeout 60 -- env "$@"; }

# persistent sessions: persist != never -> detached tmux session + re-attach (interactive: on a terminal)
mk_cfg <<'EOF'
[agent.claude]
persist = "always"
EOF
psd="$(tty_run SILOAI_DRYRUN=1 "$REPO/run.sh" claude)"
assert_contains "persist: detached run -d"     "$psd" "run -d --rm --name siloai-"
assert_contains "persist: managed label"       "$psd" "siloai.managed=1"
assert_contains "persist: tmux hold-loop helper" "$psd" "bash -l /opt/siloai/bin/silo-session claude --dangerously-skip-permissions"
assert_contains "persist: helper mounted from the host (older images)" "$psd" \
  "-v $REPO/rootfs/opt/siloai/bin/silo-session:/opt/siloai/bin/silo-session:ro"
assert_contains "persist: re-attach via exec"  "$psd" "exec -it siloai-"
assert_contains "persist: Podman permits home binds under SELinux" "$psd" "--security-opt label=disable"
session_name_from_dryrun() { printf '%s\n' "$1" | grep -oE 'siloai-[0-9a-f]{12}' | sed -n '1p'; }
stable_name="$(session_name_from_dryrun "$psd")"
stable_name_again="$(session_name_from_dryrun "$(tty_run SILOAI_DRYRUN=1 "$REPO/run.sh" claude)")"
fresh_name_a="$(session_name_from_dryrun "$(tty_run SILOAI_DRYRUN=1 SILOAI_SESSION_NEW=1 "$REPO/run.sh" claude)")"
fresh_name_b="$(session_name_from_dryrun "$(tty_run SILOAI_DRYRUN=1 SILOAI_SESSION_NEW=1 "$REPO/run.sh" claude)")"
assert_eq "persist: reconnect name remains stable" "$stable_name" "$stable_name_again"
assert "persist: new skips stable name collision" test "$fresh_name_a" != "$stable_name"
assert "persist: successive new names are unique" test "$fresh_name_a" != "$fresh_name_b"
assert_absent   "persist: isolated never"      "$(tty_run SILOAI_DRYRUN=1 SILOAI_ISOLATED=1 "$REPO/run.sh" claude)" "run -d"
# A piped stdio launch (an editor driving an ACP adapter) runs directly even with persist = "always".
psp="$(echo | SILOAI_DRYRUN=1 "$REPO/run.sh" claude 2>&1)"
assert_absent   "persist always + piped stdin: no detached session" "$psp" "run -d"
assert_absent   "persist always + piped stdin: no tmux re-attach" "$psp" "tmux attach"
assert_contains "persist always + piped stdin: direct run with stdin" "$psp" "run --rm -i "
clr_cfg
mk_cfg <<'EOF'
[agent.vibe-acp]
persist = "always"
EOF
psp="$(echo | SILOAI_DRYRUN=1 "$REPO/run.sh" vibe-acp 2>&1)"
assert_absent   "persist always + piped ACP adapter: no exec -it tmux attach" "$psp" "exec -it"
assert_contains "persist always + piped ACP adapter: direct run" "$psp" "run --rm -i "
clr_cfg
# smart default in a non-TTY (piped) context stays ephemeral — daily one-shot path unchanged
assert_contains "persist: smart+notty ephemeral" "$(dr_run claude)" "run --rm"
assert_absent   "persist: smart+notty no -d"     "$(dr_run claude)" "run -d"

# config
mk_cfg <<'EOF'
[defaults]
runtime = "vm"
[agent.claude]
args = "--xyz"
[podman]
args = "--memory=512m"
EOF
assert_contains "config: runtime=vm default"    "$(dr_silo claude)"           "silo-vm.sh claude"
assert_contains "config: explicit token wins"   "$(dr_silo container claude)" "run.sh claude"
cfgrun="$(dr_run claude)"
assert_contains "config: agent args replace"    "$cfgrun" "claude --xyz"
assert_absent   "config: baked defargs gone"    "$cfgrun" "dangerously-skip"
assert_contains "config: podman args injected"   "$cfgrun" "--memory=512m"
clr_cfg
assert_contains "no-config == built-in defargs" "$(SILOAI_CONFIG=/nonexistent dr_run claude)" "--dangerously-skip-permissions"

# wrapper generator: relocatable, no repo paths. Temp XDG so the real config is untouched.
wbin="$(mktemp -d)"; wxdg="$(mktemp -d)"; T_TMP+=("$wbin" "$wxdg")
XDG_CONFIG_HOME="$wxdg" bash "$REPO/wrappers/install.sh" --prefix "$wbin" >/dev/null 2>&1
assert       "wrapper: silo symlink"      test -L "$wbin/silo"
assert_eq    "wrapper: 56 aliases"        "56" "$(find "$wbin" -maxdepth 1 -type f | wc -l | tr -d ' ')"
assert_contains "wrapper: svmc dispatches" "$(SILOAI_DRYRUN=1 "$wbin/svmc")" "silo-vm.sh claude"
assert_eq    "wrapper_relocatable: 0 repo paths" "0" "$(grep -rlF "$REPO" "$wbin" | wc -l | tr -d ' ')"
# ticket-155: a launch refuses a group-writable config, so the seeded copy must not follow a umask 002.
wxdg2="$(mktemp -d)"; T_TMP+=("$wxdg2")
( umask 002 && unset SILOAI_CONFIG && XDG_CONFIG_HOME="$wxdg2" bash "$REPO/wrappers/install.sh" --prefix "$wbin" >/dev/null 2>&1 )
assert_eq    "wrapper: seeded config is 0600 under umask 002" "600" \
  "$(python3 -I -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$wxdg2/siloai/config.toml" 2>&1)"
assert       "wrapper: seeded config is the shipped one" cmp -s "$wxdg2/siloai/config.toml" "$REPO/config/config.toml"
cw="$REPO/../siloai-custom/wrappers/install.sh"
if [ -f "$cw" ]; then
  cbin="$(mktemp -d)"; cxdg="$(mktemp -d)"; T_TMP+=("$cbin" "$cxdg")
  XDG_CONFIG_HOME="$cxdg" bash "$cw" --prefix "$cbin" >/dev/null 2>&1
  assert_contains "custom wrapper selects custom layer" "$(cat "$cbin/sc" 2>/dev/null)" "SILOAI_LAYER=custom"
else skip "custom wrapper selects custom layer" "custom submodule absent"; fi

# landed-fix regression guards (flipped from skip; these fail if a fix is reverted). The full
# forced-failure / VM-boot runs live in the gated phases; these offline guards run every time. ---
uc="$REPO/../siloai-custom/lib/upgrade-custom.sh"
if [ -f "$uc" ]; then
  assert "upgrade_exit_nonzero (F08): propagates the failure rc" grep -qF 'exit "$fail"' "$uc"
else skip "upgrade_exit_nonzero" "custom submodule absent"; fi
assert "vm_argv_boundaries (F10a/t41): %q-quoted inner argv" grep -qF "printf '%q ' \"\$bin\"" "$REPO/silo-vm.sh"
assert "kvm_fallback (F10b): TCG fallback present"           grep -qF "accel=( -accel tcg -cpu max )" "$REPO/lib/vm-boot.sh"
assert "arm64 firmware: compact image uses -bios"            grep -qF 'fw=( -bios "$UEFI_CODE" )' "$REPO/lib/vm-boot.sh"
assert "arm64 firmware: 64 MiB image uses pflash"            grep -qF 'fw=( -drive "if=pflash,format=raw,readonly=on,file=$UEFI_CODE" )' "$REPO/lib/vm-boot.sh"
# npm_global_ownership -> real container check in 10-base; container-persist -> 40-agents.

# print mode: SILOAI_PRINT swaps in each agent's non-interactive one-shot (no tmux).
pm="$(SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" claude hi 2>&1)"
assert_contains "print: claude -> -p"     "$pm" "claude --dangerously-skip-permissions -p hi"
pm="$(SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" codex hi 2>&1)"
assert_contains "print: codex -> exec"    "$pm" "codex exec --skip-git-repo-check hi"
pm="$(SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" vibe hi 2>&1)"
assert_contains "print: vibe -> -p"       "$pm" "vibe -p hi"
# print mode forces no TTY flag even with a tty (one-shot): the -it is absent
assert_absent "print: no -it (non-interactive)" "$pm" " -it "
pm="$(SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" pi hi 2>&1)"
assert_contains "print: pi -> -p"         "$pm" "pi -p hi"
assert_absent "print: stdin is not attached" "$(SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" pi hi 2>&1 </dev/null)" " -i "
# Without a TTY, stdin is still forwarded so an editor can drive an ACP adapter over a pipe.
sp="$(echo | SILOAI_DRYRUN=1 "$REPO/run.sh" vibe-acp 2>&1)"
assert_contains "stdio: piped stdin is forwarded (-i)" "$sp" " -i "
assert_absent   "stdio: no TTY flag without a terminal" "$sp" " -it "
# Podman scans attached stdin for its detach keys even without a TTY; a piped stream must pass through intact.
assert_contains "stdio: podman detach keys disabled for piped stdin" "$sp" " --detach-keys= -w "
mk_cfg < <(printf '%s\n' '[podman]' 'args = "--detach-keys=ctrl-x"')
spk="$(echo | SILOAI_DRYRUN=1 "$REPO/run.sh" vibe-acp 2>&1)"
clr_cfg
assert_contains "stdio: configured podman args are kept" "$spk" "--detach-keys=ctrl-x"
spk_last="${spk##*--detach-keys=}"
assert_eq "stdio: the empty detach-keys flag comes last, so configured keys cannot re-enable detaching" " -w " "${spk_last:0:4}"
assert_absent   "stdio: docker gets no podman detach-keys override" \
  "$(echo | PATH="$dd_stub:$PATH" SILOAI_RUNTIME=docker SILOAI_DRYRUN=1 "$REPO/run.sh" vibe-acp 2>&1)" "--detach-keys"
assert_absent   "print: no detach-keys override in print mode" \
  "$(SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" pi hi 2>&1 </dev/null)" "--detach-keys"
# On a terminal the launch is interactive: -it, and podman's detach keys stay as configured.
mk_cfg < <(printf '%s\n' '[defaults]' 'persist = "never"')
tp="$(tty_run SILOAI_DRYRUN=1 "$REPO/run.sh" claude)"
clr_cfg
assert_contains "tty: interactive launch gets -it" "$tp" "run --rm -it "
assert_absent   "tty: detach keys untouched on a terminal" "$tp" "--detach-keys"
assert_absent   "tty: print mode gets no -it even on a terminal" "$(tty_run SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" claude hi)" " -it "
# ticket-143: a name outside the registry (crush, kilo, opencode were removed) runs as a plain command,
# unwrapped; a missing binary fails in the runtime (exit 127, "not found"), checked live in 40-agents.sh
assert_contains "unregistered: run.sh runs kilo as a plain command" "$(dr_run kilo)" " kilo"
assert_absent   "unregistered: no launcher guard" "$(dr_run kilo)" "siloai-agent"
assert_eq       "unregistered: no guard helper is left" "" "$(grep -n 'agent_guard\|A_GUARD' "$REPO/run.sh" "$REPO/silo-vm.sh" "$REPO"/lib/vm-*.sh "$REPO/lib/agents.sh")"
if SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" kilo hi >/dev/null 2>&1; then
  fail "print: an unregistered name has no print mode" "exited 0"
else ok "print: an unregistered name has no print mode"; fi
# an agent with no print mode (vibe-acp = ACP protocol only) errors instead of hanging
if SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" vibe-acp hi >/dev/null 2>&1; then
  fail "print: vibe-acp should be rejected" "exited 0"
else ok "print: vibe-acp (no print mode) errors"; fi
# silo grammar: the `p` token sets SILOAI_PRINT for both runtimes
assert_contains "print: silo p -> --print (container)" "$(SILOAI_DRYRUN=1 "$REPO/silo" p claude -- hi 2>&1)"    "run.sh --print -- claude hi"
assert_contains "print: silo vm p -> --print (vm)"     "$(SILOAI_DRYRUN=1 "$REPO/silo" vm p codex -- hi 2>&1)" "silo-vm.sh --print -- codex hi"
assert_eq "print: --print equals SILOAI_PRINT=1" "$(SILOAI_DRYRUN=1 SILOAI_PRINT=1 "$REPO/run.sh" pi hi 2>&1)" \
  "$(SILOAI_DRYRUN=1 "$REPO/run.sh" --print pi hi 2>&1)"
assert_contains "print: silo-vm.sh --print builds the exec seam" "$(dr_vm --print pi hi)" "print exec=[pi -p hi ]"

# guest helpers (ticket-133): silo-vm-run and silo-session against fake sudo/mount/setpriv/tmux
gh_t="$(mktemp -d)"; T_TMP+=("$gh_t"); mkdir -p "$gh_t/bin" "$gh_t/wd"
printf '%s\n' '#!/bin/bash' 'printf "sudo %s\n" "$*" >> "$GH_LOG"' 'case "$1" in --preserve-env=*) shift ;; esac' \
  'case "$1" in mkdir|mount) exit 0 ;; esac' 'exec "$@"' > "$gh_t/bin/sudo"
printf '%s\n' '#!/bin/bash' 'printf "setpriv %s\n" "$*" >> "$GH_LOG"' 'while [ "${1#--}" != "$1" ]; do shift; done' \
  'exec "$@"' > "$gh_t/bin/setpriv"
printf '%s\n' '#!/bin/bash' 'printf "tmux %s|url=%s|secret=%s|pwd=%s\n" "$*" "${GH_URL:-}" "${GH_SECRET:-}" "$PWD" >> "$GH_LOG"' \
  '[ "$1" != has-session ] || exit 1' > "$gh_t/bin/tmux"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$gh_t/bin/mountpoint"
chmod +x "$gh_t/bin/sudo" "$gh_t/bin/setpriv" "$gh_t/bin/tmux" "$gh_t/bin/mountpoint"
gh_run() { : > "$gh_t/log"; (cd / && GH_LOG="$gh_t/log" PATH="$gh_t/bin:$PATH" "$@"); }
gh_vm="$REPO/rootfs/opt/siloai/bin/silo-vm-run"
printf 'export GH_SECRET=s3cret GH_URL=http://10.0.2.2:4000\n' > "$gh_t/env"
gh_run "$gh_vm" --share virtiofs --workdir "$gh_t/wd" --env-file "$gh_t/env" \
  --tmux claude -- claude --dangerously-skip-permissions "two words"
gh_log="$(cat "$gh_t/log")"
assert_contains "silo-vm-run: mounts the share" "$gh_log" "sudo mount -t virtiofs workdir $gh_t/wd"
assert_contains "silo-vm-run: tmux keeps the argv boundaries" "$gh_log" "tmux new -A -s claude claude --dangerously-skip-permissions two\\ words "
assert_contains "silo-vm-run: sourced URL and secret reach the agent, in the workdir" "$gh_log" "|url=http://10.0.2.2:4000|secret=s3cret|pwd=$gh_t/wd"
assert          "silo-vm-run: secret file removed after sourcing" test ! -e "$gh_t/env"
gh_run "$gh_vm" --env-file "$gh_t/env" --env-required --tmux claude -- claude; gh_rc=$?
assert_eq       "silo-vm-run: a required secret file that is missing exits 2" "2" "$gh_rc"
gh_out="$(gh_run "$gh_vm" --command -- 'echo seam-ran; exit 3' 2>&1)"; gh_rc=$?
assert_eq       "silo-vm-run: exec seam propagates the rc" "3" "$gh_rc"
assert_contains "silo-vm-run: exec seam runs the command string" "$gh_out" "seam-ran"
printf 'export GH_SECRET=s3cret\n' > "$gh_t/env"
gh_run "$gh_vm" --strict --share virtiofs --workdir "$gh_t/wd" --env-file "$gh_t/env" --env-required \
  --harden --preserve HOME,PATH,TERM,GH_SECRET --tmux pi -- pi
gh_log="$(cat "$gh_t/log")"
assert_contains "silo-vm-run: hardened launch drops to dev with setpriv" "$gh_log" \
  "sudo --preserve-env=HOME,PATH,TERM,GH_SECRET setpriv --reuid=dev --regid=dev --init-groups --no-new-privs --bounding-set=-all --inh-caps=-all --ambient-caps=-all $gh_vm --as-dev --workdir $gh_t/wd --tmux pi -- pi"
assert_contains "silo-vm-run: hardened env file sourced before the drop, agent in the workdir" "$gh_log" \
  "tmux new -A -s pi pi |url=|secret=s3cret|pwd=$gh_t/wd"
assert          "silo-vm-run: hardened env file removed by the control user" test ! -e "$gh_t/env"
gh_run bash "$REPO/rootfs/opt/siloai/bin/silo-session" claude "two words"
assert_contains "silo-session: one tmux session, argv quoted once" "$(cat "$gh_t/log")" "tmux new-session -d -s main claude two\\ words "
assert          "silo-vm.sh copies the guest launcher into the overlay" grep -qF -- '--copy-in "$HERE/rootfs/opt/siloai/bin/silo-vm-run:/opt/siloai/bin"' "$REPO/lib/vm-prepare.sh"
assert_absent   "silo-vm.sh: no nested printf %q launch chain" "$(cat "$REPO/silo-vm.sh" "$REPO"/lib/vm-*.sh)" 'bash -c $(printf %q'

# one config.toml reader (siloai_config_lookup) and the jq registry read
mk_cfg < <(printf '%s\n' '[defaults] # trailing comment' 'data_env = ""' 'persist = "never"' '[agent.claude]' 'data_env = "FOO"')
assert_eq "config: header with a trailing comment"       "never" "$(siloai_config_get defaults persist)"
assert    "config: a present empty key is found"         siloai_config_lookup defaults data_env
assert    "config: an absent key is reported absent"     bash -c ". '$REPO/lib/common.sh'; ! siloai_config_lookup defaults nothing"
assert_eq "config: data_setting prefers the agent"       "FOO" "$(HERE="$REPO"; . "$REPO/lib/data-policy.sh"; siloai_data_setting claude data_env x)"
assert_eq "config: data_setting keeps a present empty key" "" "$(HERE="$REPO"; . "$REPO/lib/data-policy.sh"; siloai_data_setting codex data_env x)"
assert_eq "config: data_setting falls back to the default" "x" "$(HERE="$REPO"; . "$REPO/lib/data-policy.sh"; siloai_data_setting codex data_gh x)"
clr_cfg
printf '{"qemu_pid":42,"agent":"claude","vfsd_pid":""}\n' > "$gh_t/reg.json"
assert_eq "registry: jq reads a number" "42" "$(siloai_reg_get "$gh_t/reg.json" qemu_pid)"
assert_eq "registry: missing key is empty" "" "$(siloai_reg_get "$gh_t/reg.json" overlay)"
assert_eq "registry: unreadable file is empty" "" "$(siloai_reg_get "$gh_t/none.json" agent)"

# JSON boundary to lib/*.py: launch helpers parse it with jq, never by line position
assert_absent "boundary: no positional mapfile parsing in data-policy.sh" "$(cat "$REPO/lib/data-policy.sh")" "mapfile"
assert_absent "boundary: no read -r pairs from snapshot helpers" "$(cat "$REPO/run.sh" "$REPO/silo")" "read -r _snap_run"
gh_json="$(HERE="$REPO"; . "$REPO/lib/launch.sh"; siloai_json_vars '{"a":"x y","b":true,"c":null,"d":["P","Q"]}' A=.a B=.b C=.c 'D=.d | join(" ")'; printf '%s|%s|%s|%s' "$A" "$B" "$C" "$D")"
assert_eq "boundary: siloai_json_vars maps strings, booleans, null and arrays" "x y|true||P Q" "$gh_json"
assert_eq "boundary: find_tree in bash matches silo-core project_home find" \
  "$("$REPO/dist/silo-core" project_home find --start "$gh_t/wd" 2>/dev/null; echo "rc=$?")" \
  "$(HERE="$REPO"; . "$REPO/lib/launch.sh"; siloai_find_tree "$gh_t/wd"; echo "rc=$?")"

# A-F6: the agy and AWS CLI installers verify what they download (fake curl serving $DL_WEB/<url basename>).
dw="$(mktemp -d)"; T_TMP+=("$dw"); mkdir -p "$dw/bin" "$dw/web"
cat > "$dw/bin/curl" <<'CURL'
#!/bin/sh
out=""; url=""; prev=""
for a; do [ "$prev" = -o ] && out="$a"; case "$a" in http*) url="$a" ;; esac; prev="$a"; done
printf '%s\n' "$url" >> "$DL_LOG"
f="$DL_WEB/${url##*/}"; [ -f "$f" ] || exit 22
cp "$f" "$out"
CURL
printf '#!/bin/sh\nprintf "unzip\\n" >> "$DL_LOG"\nexit 1\n' > "$dw/bin/unzip"
chmod +x "$dw/bin/curl" "$dw/bin/unzip"
mkdir -p "$dw/pkg"; printf '#!/bin/sh\necho "agy 9.8.7"\n' > "$dw/pkg/antigravity"; chmod +x "$dw/pkg/antigravity"
tar -czf "$dw/web/cli.tar.gz" -C "$dw/pkg" antigravity
dw_manifest() { for p in linux_amd64 linux_arm64; do
  printf '{\n  "version": "%s",\n  "url": "https://example.invalid/r/cli.tar.gz",\n  "sha512": "%s"\n}\n' "$1" "$2" > "$dw/web/$p.json"; done; }
dw_agy() { rm -rf "$dw/out"; : > "$dw/log"
  env PATH="$dw/bin:$PATH" DL_WEB="$dw/web" DL_LOG="$dw/log" SILOAI_DL_TRIES=1 ANTIGRAVITY_DIR="$dw/out" \
    ANTIGRAVITY_REQUIRED=1 AGY_MANIFEST_BASE=https://example.invalid/manifests "$@" bash "$REPO/lib/35-antigravity.sh" >/dev/null 2>&1; }
dw_manifest 9.8.7 "$(sha512sum < "$dw/web/cli.tar.gz" | cut -d' ' -f1)"
dw_agy AGY_VERSION=9.8.7; dw_rc=$?
assert_eq "agy: a payload matching the manifest SHA-512 installs" "0" "$dw_rc"
assert    "agy: the binary is installed" test -x "$dw/out/agy"
assert_absent "agy: no remote install script is run" "$(cat "$dw/log")" "install.sh"
dw_manifest 9.8.7 "$(printf '%0128d' 0)"
dw_agy AGY_VERSION=9.8.7; dw_rc=$?
assert_eq "agy: a payload with another SHA-512 fails the build" "1" "$dw_rc"
assert    "agy: nothing installed on a SHA-512 mismatch" test ! -e "$dw/out/agy"
dw_manifest 9.9.9 "$(sha512sum < "$dw/web/cli.tar.gz" | cut -d' ' -f1)"
dw_agy AGY_VERSION=9.8.7; dw_rc=$?
assert_eq "agy: a manifest of another version fails the build" "1" "$dw_rc"
assert_absent "agy: the payload of another version is never downloaded" "$(cat "$dw/log")" "cli.tar.gz"
# A manifest that matches but a binary that reports another version must not replace a working agy.
printf '#!/bin/sh\necho "agy 1.0.0"\n' > "$dw/pkg/antigravity"; tar -czf "$dw/web/cli.tar.gz" -C "$dw/pkg" antigravity
dw_manifest 9.8.7 "$(sha512sum < "$dw/web/cli.tar.gz" | cut -d' ' -f1)"
dw_agy_keep() { mkdir -p "$dw/out"; printf '#!/bin/sh\necho "agy 9.8.6 WORKING"\n' > "$dw/out/agy"; chmod 755 "$dw/out/agy"; : > "$dw/log"
  env PATH="$dw/bin:$PATH" DL_WEB="$dw/web" DL_LOG="$dw/log" SILOAI_DL_TRIES=1 ANTIGRAVITY_DIR="$dw/out" \
    ANTIGRAVITY_REQUIRED=1 AGY_MANIFEST_BASE=https://example.invalid/manifests AGY_VERSION=9.8.7 \
    bash "$REPO/lib/35-antigravity.sh" >/dev/null 2>&1; }
dw_agy_keep; dw_rc=$?
assert_eq "agy: a binary reporting another version fails the build" "1" "$dw_rc"
assert_eq "agy: a version mismatch leaves the existing agy intact" "agy 9.8.6 WORKING" "$("$dw/out/agy" 2>/dev/null)"
assert_eq "agy: no staged copy is left in the install directory" "agy" "$(ls -A "$dw/out" | tr '\n' ' ' | sed 's/ $//')"
dw_latest() { mkdir -p "$dw/out"; printf '#!/bin/sh\necho "agy 9.8.6 WORKING"\n' > "$dw/out/agy"; chmod 755 "$dw/out/agy"; : > "$dw/log"
  env PATH="$dw/bin:$PATH" DL_WEB="$dw/web" DL_LOG="$dw/log" SILOAI_DL_TRIES=1 ANTIGRAVITY_DIR="$dw/out" \
    ANTIGRAVITY_REQUIRED=1 AGY_MANIFEST_BASE=https://example.invalid/manifests AGY_VERSION=latest \
    bash "$REPO/lib/35-antigravity.sh" >/dev/null 2>&1; }
for dw_case in 'echo "agy 9.8.7"; exit 1' 'echo "agy 1.0.0"'; do
  printf '#!/bin/sh\n%s\n' "$dw_case" > "$dw/pkg/antigravity"; tar -czf "$dw/web/cli.tar.gz" -C "$dw/pkg" antigravity
  dw_manifest 9.8.7 "$(sha512sum < "$dw/web/cli.tar.gz" | cut -d' ' -f1)"
  dw_latest; dw_rc=$?
  assert_eq "agy latest ($dw_case): a digest-matching binary that fails its check fails the build" "1" "$dw_rc"
  assert_eq "agy latest ($dw_case): the existing agy is kept" "agy 9.8.6 WORKING" "$("$dw/out/agy" 2>/dev/null)"
done
printf '#!/bin/sh\necho "agy 9.8.7"\n' > "$dw/pkg/antigravity"; tar -czf "$dw/web/cli.tar.gz" -C "$dw/pkg" antigravity
dw_manifest 9.8.7 "$(sha512sum < "$dw/web/cli.tar.gz" | cut -d' ' -f1)"
dw_latest; dw_rc=$?
assert_eq "agy latest: a binary reporting the manifest version installs" "0|agy 9.8.7" "$dw_rc|$("$dw/out/agy" 2>/dev/null)"
printf '#!/bin/sh\necho "agy 9.8.7"; exit 1\n' > "$dw/pkg/antigravity"; tar -czf "$dw/web/cli.tar.gz" -C "$dw/pkg" antigravity
dw_manifest 9.8.7 "$(sha512sum < "$dw/web/cli.tar.gz" | cut -d' ' -f1)"
dw_agy_keep; dw_rc=$?
assert_eq "agy pinned: a matching binary whose --version exits non-zero fails the build" "1|agy 9.8.6 WORKING" "$dw_rc|$("$dw/out/agy" 2>/dev/null)"
head -c 100 /dev/urandom > "$dw/web/awscli-exe-linux-$(uname -m).zip"
head -c 100 /dev/urandom > "$dw/web/awscli-exe-linux-$(uname -m).zip.sig"
: > "$dw/log"
env PATH="$dw/bin:$PATH" DL_WEB="$dw/web" DL_LOG="$dw/log" SILOAI_DL_TRIES=1 bash "$REPO/lib/40-awscli.sh" >/dev/null 2>&1; dw_rc=$?
assert    "awscli: an unsigned zip fails the build" test "$dw_rc" -ne 0
assert_contains "awscli: the detached signature is fetched" "$(cat "$dw/log")" ".zip.sig"
assert_absent "awscli: an unsigned zip is never unpacked" "$(cat "$dw/log")" "unzip"
assert_eq "awscli: the embedded key is the pinned AWS CLI Team key" \
  "$(sed -n 's/^AWSCLI_KEY_FPR=//p' "$REPO/lib/40-awscli.sh")" \
  "$(sed -n '/^-----BEGIN PGP/,/^-----END PGP/p' "$REPO/lib/40-awscli.sh" | gpg --batch --with-colons --show-keys 2>/dev/null | awk -F: '$1=="fpr" && !found++ {print $10}')"

# A-F9: `silo stop|attach <name>` acts only on siloai.managed=1 containers, resolved to their ID first.
sm="$(mktemp -d)"; T_TMP+=("$sm")
# WHY: like podman and docker, the fake prints 12-character IDs unless --no-trunc asks for the full 64.
sm_a="aaaaaaaaaaaa1111$(printf '0%.0s' $(seq 48))"; sm_b="bbbbbbbbbbbb2222$(printf '0%.0s' $(seq 48))"
cat > "$sm/rt" <<'RT'
#!/bin/sh
printf '%s\n' "$*" >> "$SM_LOG"
id() { case " $* " in *" --no-trunc "*) printf '%s' "$1" ;; *) printf '%.12s' "$1" ;; esac; }
case "$1" in
  ps) a="$(id "$SM_A" "$@")"; b="$(id "$SM_B" "$@")"
      case "$*" in *label=siloai.managed=1*) printf '%s\tsilo-claude-1\n' "$a"
                                             [ -z "${SM_C:-}" ] || printf '%s\tsilo-codex-2\n' "$(id "$SM_C" "$@")" ;;
                   *) printf '%s\tsilo-claude-1\n%s\tpostgres\n' "$a" "$b" ;; esac ;;
esac
exit 0
RT
chmod +x "$sm/rt"
sm_silo() { : > "$sm/log"; XDG_STATE_HOME="$sm/state" SM_LOG="$sm/log" SM_A="$sm_a" SM_B="$sm_b" SILOAI_RUNTIME="$sm/rt" "$REPO/silo" "$@" 2>&1; }
sm_out="$(sm_silo stop postgres)"; sm_rc=$?
assert_eq       "silo stop: an unmanaged container name is refused" "1" "$sm_rc"
assert_contains "silo stop: an unmanaged container name is reported missing" "$sm_out" "no such session 'postgres'"
assert_absent   "silo stop: the unmanaged container is never stopped" "$(cat "$sm/log")" "stop"
sm_out="$(sm_silo attach postgres)"; sm_rc=$?
assert_eq       "silo attach: an unmanaged container name is refused" "1" "$sm_rc"
assert_absent   "silo attach: no exec into the unmanaged container" "$(cat "$sm/log")" "exec"
sm_out="$(sm_silo stop silo-claude-1)"; sm_rc=$?
assert_eq       "silo stop: a managed session stops" "0" "$sm_rc"
assert_contains "silo stop: the managed session is stopped by its full ID" "$(cat "$sm/log")" "stop $sm_a"
sm_silo attach silo-claude-1 >/dev/null
assert_contains "silo attach: the managed session is attached by its full ID" "$(cat "$sm/log")" "exec -it $sm_a tmux attach -t main"
for sm_bad in aaaaaaaaaaaaBAD aaaaaaaaaaaa1111BAD "${sm_a}0" aaaaaaaaaaa AAAAAAAAAAAA1111; do
  sm_out="$(sm_silo stop "$sm_bad")"; sm_rc=$?
  assert_eq       "silo stop: malformed selector $sm_bad is refused" "1" "$sm_rc"
  assert_absent   "silo stop: malformed selector $sm_bad stops nothing" "$(cat "$sm/log")" "stop "
done
sm_silo stop aaaaaaaaaaaa1111 >/dev/null; sm_rc=$?
assert_eq       "silo stop: a unique hex prefix stops the session by its full ID" "0|stop $sm_a" "$sm_rc|$(grep '^stop' "$sm/log")"
sm_silo stop "$sm_a" >/dev/null; sm_rc=$?
assert_eq       "silo stop: a full ID stops the session" "0|stop $sm_a" "$sm_rc|$(grep '^stop' "$sm/log")"
sm_c="aaaaaaaaaaaa3333$(printf '0%.0s' $(seq 48))"
sm_out="$(SM_C="$sm_c" sm_silo stop aaaaaaaaaaaa)"; sm_rc=$?
assert_eq       "silo stop: an ambiguous prefix is refused" "1|" "$sm_rc|$(grep '^stop' "$sm/log")"
sm_out="$(SM_C="$sm_c" sm_silo stop --all)"; sm_rc=$?
assert_eq       "silo stop --all: every listed session is stopped by its snapshot full ID" "0|stop $sm_a|stop $sm_c" \
  "$sm_rc|$(grep '^stop' "$sm/log" | paste -sd '|')"
assert_contains "silo stop --all: the stopped sessions are reported by name" "$sm_out" $'stopped silo-claude-1\nstopped silo-codex-2'
assert_contains "silo stop --all: the snapshot lists full IDs" "$(grep '^ps' "$sm/log")" "--no-trunc"
mkdir -p "$sm/vm"; : > "$sm/vm/overlay.qcow2"
bash -c 'n="$1"; shift; exec -a "$n" python3 -c "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(120)" "$@"' \
  _ qemu-system-x86_64 -drive "file=$sm/vm/overlay.qcow2,format=qcow2" & sm_q=$!
sleep 0.3
XDG_STATE_HOME="$sm/state" siloai_vm_write "$sm/state/siloai/vms/stubborn1.json" \
  "{\"qemu_pid\":$sm_q,\"overlay\":\"$sm/vm/overlay.qcow2\",\"agent\":\"claude\"}"
sm_out="$(SILOAI_VM_STOP_WAIT=1 sm_silo stop --all)"; sm_rc=$?
assert_eq       "silo stop --all: a VM that keeps running fails the stop" "1" "$sm_rc"
assert_contains "silo stop --all: the container sessions are still stopped" "$(grep '^stop' "$sm/log")" "stop $sm_a"
assert_contains "silo stop --all: the surviving VM is reported" "$sm_out" "QEMU of vm:stubborn still runs"
assert          "silo stop --all: the surviving VM keeps its registry entry" test -e "$sm/state/siloai/vms/stubborn1.json"
assert          "silo stop --all: and its overlay" test -e "$sm/vm/overlay.qcow2"
kill -KILL "$sm_q" 2>/dev/null; wait "$sm_q" 2>/dev/null
sm_out="$(sm_silo stop --all)"; sm_rc=$?
assert_eq       "silo stop --all: once that QEMU is gone the stop succeeds" "0" "$sm_rc"

# VM session registry module (lib/vm-registry.sh): now sourceable + unit-testable offline.
vr="$(mktemp -d)"; T_TMP+=("$vr")
mkdir -p "$vr/s1"
bash -c 'n="$1"; shift; exec -a "$n" python3 -c "import time; time.sleep(300)" "$@"' _ qemu-system-x86_64 -drive "file=$vr/s1/overlay.qcow2,format=qcow2" & vr_qemu=$!
(
  export XDG_STATE_HOME="$vr" SILOAI_VM_ORPHAN_AGE=99999   # high age -> GC touches only the registry, not /tmp scan
  rd="$(siloai_vm_regdir)"
  siloai_vm_write "$rd/dead.json" '{"qemu_pid":999999,"overlay":"/tmp/siloai-none"}'
  siloai_vm_write "$rd/live.json" "{\"qemu_pid\":$vr_qemu,\"overlay\":\"$vr/s1/overlay.qcow2\",\"agent\":\"claude\"}"
  siloai_vm_gc
  [ ! -e "$rd/dead.json" ] && [ -e "$rd/live.json" ]
) && ok "vm_registry: GC reaps dead, keeps live" || fail "vm_registry: GC" "dead kept / live dropped"
assert_eq "vm_registry: reg_live_files lists only the live entry" "1" \
  "$(XDG_STATE_HOME="$vr" siloai_reg_live_files | grep -c . )"
# A-F5: after a reboot a recorded pid can belong to an unrelated host process; it must not count as the VM,
# be listed, or be signalled by stop or GC. A-F4: teardown also drops the host copy of the secret env file.
mkdir -p "$vr/s2" "$vr/s3"; : > "$vr/s2/vmenv"; : > "$vr/s3/vmenv"
sleep 300 & vr_other=$!; sleep 300 & vr_other2=$!
(
  export XDG_STATE_HOME="$vr"
  rd="$(siloai_vm_regdir)"
  siloai_vm_write "$rd/reused.json" "{\"qemu_pid\":$vr_other,\"overlay\":\"$vr/s2/overlay.qcow2\",\"vfsd_pid\":\"$vr_other2\"}"
  siloai_vm_write "$rd/reused2.json" "{\"qemu_pid\":$vr_other2,\"overlay\":\"$vr/s3/overlay.qcow2\",\"vfsd_pid\":\"$vr_other\"}"
)
assert_eq "vm_registry: a reused qemu pid is not listed as live" "1" "$(XDG_STATE_HOME="$vr" siloai_reg_live_files | grep -c . )"
XDG_STATE_HOME="$vr" siloai_vm_stop_file "$vr/siloai/vms/reused.json" >/dev/null
sleep 0.2
assert "vm_registry: stop leaves an unrelated process at a recorded qemu or virtiofsd pid alone" bash -c "kill -0 $vr_other && kill -0 $vr_other2"
assert "vm_registry: stop removes the host secret env file" test ! -e "$vr/s2/vmenv"
XDG_STATE_HOME="$vr" SILOAI_VM_ORPHAN_AGE=99999 siloai_vm_gc
sleep 0.2
assert "vm_registry: GC leaves an unrelated process at a recorded pid alone" bash -c "kill -0 $vr_other && kill -0 $vr_other2"
assert "vm_registry: GC drops the stale entry" test ! -e "$vr/siloai/vms/reused2.json"
assert "vm_registry: GC removes the host secret env file of a dead session" test ! -e "$vr/s3/vmenv"
assert "vm_registry: GC keeps the live entry" test -e "$vr/siloai/vms/live.json"
# A-F5 round 2: processes that only name the session's overlay or sockets in their arguments (a file viewer, a
# backup) are neither the session's QEMU nor its helpers, and are never listed or signalled.
mkdir -p "$vr/s4"; : > "$vr/s4/vmenv"
bash -c 'n="$1"; shift; exec -a "$n" python3 -c "import time; time.sleep(300)" "$@"' _ less "$vr/s4/overlay.qcow2" & vr_viewer=$!
bash -c 'n="$1"; shift; exec -a "$n" python3 -c "import time; time.sleep(300)" "$@"' _ rsync "--socket-path=$vr/s4/vfs.sock" "$vr/s4/overlay.qcow2" & vr_backup=$!
bash -c 'n="$1"; shift; exec -a "$n" python3 -c "import time; time.sleep(300)" "$@"' _ python3 /usr/bin/other.py --socket "$vr/s4/browser-9222.sock" & vr_py=$!
bash -c 'n="$1"; shift; exec -a "$n" python3 -c "import time; time.sleep(300)" "$@"' _ qemu-system-x86_64 -drive "file=$vr/s4/overlay.qcow2.bak,format=qcow2" & vr_otherqemu=$!
XDG_STATE_HOME="$vr" siloai_vm_write "$vr/siloai/vms/named.json" \
  "{\"qemu_pid\":$vr_viewer,\"overlay\":\"$vr/s4/overlay.qcow2\",\"vfsd_pid\":\"$vr_backup\",\"helper_pids\":\"$vr_py $vr_otherqemu\"}"
assert_eq "vm_registry: a process naming the overlay is not listed as the VM" "1" "$(XDG_STATE_HOME="$vr" siloai_reg_live_files | grep -c . )"
assert    "vm_registry: a viewer of the overlay is not taken for qemu" bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; ! siloai_vm_pid_is "$2" qemu "$3"' _ "$REPO" "$vr_viewer" "$vr/s4/overlay.qcow2"
assert    "vm_registry: qemu booting another overlay is not taken for this one" bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; ! siloai_vm_pid_is "$2" qemu "$3"' _ "$REPO" "$vr_otherqemu" "$vr/s4/overlay.qcow2"
XDG_STATE_HOME="$vr" siloai_vm_stop_file "$vr/siloai/vms/named.json" >/dev/null
sleep 0.2
assert "vm_registry: stop leaves processes that only name the session paths alone" \
  bash -c "kill -0 $vr_viewer && kill -0 $vr_backup && kill -0 $vr_py && kill -0 $vr_otherqemu"
assert "vm_registry: stop still drops the entry and the vmenv" bash -c "test ! -e '$vr/siloai/vms/named.json' && test ! -e '$vr/s4/vmenv'"
# A-F5 round 3: orphan GC signals only processes siloai_vm_pid_is names as the orphan's QEMU or helpers; a viewer
# naming a socket path and a QEMU whose `file=<overlay>,` is not a -drive value survive. A pgrep shim limits the
# scan to this test's processes, so no live VM of another session on this host is touched.
vo1="$(mktemp -d /tmp/siloai-vm.XXXXXX)"; vo2="$(mktemp -d /tmp/siloai-vm.XXXXXX)"; T_TMP+=("$vo1" "$vo2")
vo_spawn() { bash -c 'n="$1"; shift; exec -a "$n" python3 -c "import time; time.sleep(300)" "$@"' _ "$@" & }
vo_spawn qemu-system-x86_64 -drive "file=$vo1/overlay.qcow2,format=qcow2"; vo_qemu=$!
vo_spawn virtiofsd "--socket-path=$vo1/vfs.sock" --shared-dir /nonexistent; vo_vfsd=$!
"$REPO/dist/silo-core" vm_browser_bridge --runtime /bin/false --container fixture --port 9222 --socket "$vo1/browser-9222.sock" & vo_bridge=$!
vo_spawn less "$vo1/vfs.sock" "$vo1/browser-9222.sock"; vo_viewer=$!
vo_spawn qemu-system-x86_64 -name "file=$vo2/overlay.qcow2,x" -drive "file=/nonexistent.qcow2,format=qcow2"; vo_decoy=$!
mkdir -p "$vr/pgrep-shim"
printf '%s\n' "$vo_qemu" "$vo_vfsd" "$vo_bridge" "$vo_viewer" "$vo_decoy" > "$vr/pgrep-shim/pids"
printf '#!/bin/sh\n%s "$@" | grep -xF -f %s\n' "$(command -v pgrep)" "$(printf %q "$vr/pgrep-shim/pids")" > "$vr/pgrep-shim/pgrep"
chmod +x "$vr/pgrep-shim/pgrep"
sleep 0.3
assert    "vm_registry: qemu naming the overlay outside -drive is not taken for qemu" bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; ! siloai_vm_pid_is "$2" qemu "$3"' _ "$REPO" "$vo_decoy" "$vo2/overlay.qcow2"
(PATH="$vr/pgrep-shim:$PATH" XDG_STATE_HOME="$vr/orphan" SILOAI_VM_ORPHAN_AGE=0 siloai_vm_gc)
sleep 0.3
assert "vm_registry: orphan GC stops the orphaned qemu and its helpers" \
  bash -c "! kill -0 $vo_qemu 2>/dev/null && ! kill -0 $vo_vfsd 2>/dev/null && ! kill -0 $vo_bridge 2>/dev/null"
assert "vm_registry: orphan GC leaves a process that only names a session socket alone" kill -0 "$vo_viewer"
assert "vm_registry: orphan GC leaves a qemu whose overlay path is not a -drive value alone" kill -0 "$vo_decoy"
assert "vm_registry: orphan GC removes the orphan's session directory" test ! -e "$vo1"
kill "$vo_qemu" "$vo_vfsd" "$vo_bridge" "$vo_viewer" "$vo_decoy" 2>/dev/null
wait "$vo_qemu" "$vo_vfsd" "$vo_bridge" "$vo_viewer" "$vo_decoy" 2>/dev/null
# WHY: GC runs under errexit and pipefail here, as in silo-vm.sh; the shim nominates a reaped pid first.
vg="$(mktemp -d /tmp/siloai-vm.XXXXXX)"; T_TMP+=("$vg")
sleep 0 & vg_gone=$!; wait "$vg_gone" 2>/dev/null
vo_spawn qemu-system-x86_64 -drive "file=$vg/overlay.qcow2,format=qcow2"; vg_qemu=$!
mkdir -p "$vr/pgrep-gone"; printf '%s\n' "$vg_qemu" > "$vr/pgrep-gone/pids"
printf '#!/bin/sh\necho %s\n%s "$@" | grep -xF -f %s\n' "$vg_gone" "$(command -v pgrep)" "$(printf %q "$vr/pgrep-gone/pids")" > "$vr/pgrep-gone/pgrep"
chmod +x "$vr/pgrep-gone/pgrep"
sleep 0.3
PATH="$vr/pgrep-gone:$PATH" XDG_STATE_HOME="$vr/gone" SILOAI_VM_ORPHAN_AGE=0 \
  bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; siloai_vm_gc' _ "$REPO"; vg_rc=$?
sleep 0.3
assert_eq "vm_registry: orphan GC skips a candidate that vanished before ps" "0" "$vg_rc"
assert    "vm_registry: orphan GC still reaps the next orphan" bash -c "! kill -0 $vg_qemu 2>/dev/null"
kill "$vg_qemu" 2>/dev/null; wait "$vg_qemu" 2>/dev/null
mkdir -p "$vr/s5"; : > "$vr/s5/overlay.qcow2"
XDG_STATE_HOME="$vr/unk" siloai_vm_write "$vr/unk/siloai/vms/unk.json" "{\"qemu_pid\":$$,\"overlay\":\"$vr/s5/overlay.qcow2\"}"
vu_run() { XDG_STATE_HOME="$vr/unk" bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; siloai_vm_pid_is() { return 2; }; '"$1" _ "$REPO"; }
vu_run siloai_vm_gc; vg_rc=$?
assert_eq "vm_registry: GC succeeds with an uninspectable QEMU" "0" "$vg_rc"
assert    "vm_registry: GC keeps the entry of an uninspectable QEMU" test -e "$vr/unk/siloai/vms/unk.json"
assert    "vm_registry: GC keeps the overlay of an uninspectable QEMU" test -e "$vr/s5/overlay.qcow2"
vu_run 'siloai_vm_stop_file "$XDG_STATE_HOME/siloai/vms/unk.json"' >/dev/null 2>&1; vg_rc=$?
assert_eq "vm_registry: stop fails for an uninspectable QEMU" "1" "$vg_rc"
assert    "vm_registry: stop keeps the entry of an uninspectable QEMU" test -e "$vr/unk/siloai/vms/unk.json"
# WHY: _SILOAI_PROC points the real inspection code at a fake /proc: a cmdline that is a directory fails its read
# after the open (EISDIR), and a pid with no entry stands for one procfs hides.
fp="$vr/fakeproc"; mkdir -p "$fp/self" "$fp/4242/cmdline" "$fp/4343" "$fp/4444" "$fp/4545"
printf 'qemu-system-x86_64\0-drive\0file=%s,format=qcow2\0' "$vr/s5/overlay.qcow2" > "$fp/4343/cmdline"
: > "$fp/4444/cmdline"
printf 'qemu-system-x86_64\0-name\0vm' > "$fp/4545/cmdline"
fp_is() { bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; _SILOAI_PROC="$2"; rc=0; siloai_vm_pid_is "$3" qemu "$4" || rc=$?; echo "$rc"' \
  _ "$REPO" "$fp" "$1" "$vr/s5/overlay.qcow2"; }
assert_eq "vm_registry inspect: a complete matching argv is the session's QEMU (0)" "0" "$(fp_is 4343)"
assert_eq "vm_registry inspect: an empty argv (zombie) is confirmed gone (1)" "1" "$(fp_is 4444)"
assert_eq "vm_registry inspect: a complete other argv (no trailing NUL) is a mismatch (1)" "1" "$(fp_is 4545)"
assert_eq "vm_registry inspect: a read failure after the open is inconclusive (2)" "2" "$(fp_is 4242)"
sleep 0 & fp_gone=$!; wait "$fp_gone" 2>/dev/null
assert_eq "vm_registry inspect: a pid kill -0 reports absent (ESRCH) is gone (1)" "1" "$(fp_is "$fp_gone")"
assert_eq "vm_registry inspect: a live pid that procfs hides is inconclusive (2)" "2" "$(fp_is "$$")"
assert_eq "vm_registry inspect: a hidden pid of another user (EPERM) is inconclusive (2)" "2" "$(fp_is 1)"
mkdir -p "$vr/s7"; : > "$vr/s7/overlay.qcow2"
XDG_STATE_HOME="$vr/hid" siloai_vm_write "$vr/hid/siloai/vms/hid.json" "{\"qemu_pid\":$$,\"overlay\":\"$vr/s7/overlay.qcow2\"}"
XDG_STATE_HOME="$vr/hid" SILOAI_VM_ORPHAN_AGE=99999 bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; _SILOAI_PROC="$2"; siloai_vm_gc' _ "$REPO" "$fp"; vg_rc=$?
assert_eq "vm_registry inspect: GC succeeds with a live pid procfs hides" "0" "$vg_rc"
assert    "vm_registry inspect: GC keeps the entry of a live pid procfs hides" test -e "$vr/hid/siloai/vms/hid.json"
assert    "vm_registry inspect: GC keeps the overlay of a live pid procfs hides" test -e "$vr/s7/overlay.qcow2"
mkdir -p "$vr/s6"; : > "$vr/s6/overlay.qcow2"
XDG_STATE_HOME="$vr/rd" siloai_vm_write "$vr/rd/siloai/vms/rd.json" "{\"qemu_pid\":4242,\"overlay\":\"$vr/s6/overlay.qcow2\"}"
XDG_STATE_HOME="$vr/rd" SILOAI_VM_ORPHAN_AGE=99999 bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; _SILOAI_PROC="$2"; siloai_vm_gc' _ "$REPO" "$fp"; vg_rc=$?
assert_eq "vm_registry inspect: GC succeeds after a cmdline read failure" "0" "$vg_rc"
assert    "vm_registry inspect: GC keeps the entry after a cmdline read failure" test -e "$vr/rd/siloai/vms/rd.json"
assert    "vm_registry inspect: GC keeps the overlay after a cmdline read failure" test -e "$vr/s6/overlay.qcow2"
assert_absent "vm_registry: no Bash 4.4-only mapfile -d" "$(grep -v '^[[:space:]]*#' "$REPO/lib/vm-registry.sh" | grep 'mapfile -d')" "mapfile"
vo_spawn qemu-system-x86_64 -name "a b" -drive "file=$vr/s5/overlay.qcow2"; vg_qemu=$!
sleep 0.3
assert    "vm_registry: the argv reader keeps spaces and the last argument" bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; siloai_vm_pid_is "$2" qemu "$3"' _ "$REPO" "$vg_qemu" "$vr/s5/overlay.qcow2"
kill "$vg_qemu" 2>/dev/null; wait "$vg_qemu" 2>/dev/null
assert    "vm_registry: a pid with no process is confirmed gone (status 1)" bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; rc=0; siloai_vm_pid_is "$2" qemu "$3" || rc=$?; [ "$rc" = 1 ]' _ "$REPO" "$vg_qemu" "$vr/s5/overlay.qcow2"
kill "$vr_other" "$vr_other2" "$vr_qemu" "$vr_viewer" "$vr_backup" "$vr_py" "$vr_otherqemu" 2>/dev/null
wait "$vr_other" "$vr_other2" "$vr_qemu" "$vr_viewer" "$vr_backup" "$vr_py" "$vr_otherqemu" 2>/dev/null
assert "vm_registry: mutations are flock-guarded (DC-08)" grep -q 'flock 9' "$REPO/lib/vm-registry.sh"
assert "vm_registry: silo-vm + silo source the module" bash -c "grep -q vm-registry.sh '$REPO/silo-vm.sh' && grep -q vm-registry.sh '$REPO/silo'"
