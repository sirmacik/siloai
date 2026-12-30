#!/usr/bin/env bash
# Offline tests for ticket-150 (on-demand auth cloning + init detection) and
# ticket-151 (zero-config `silo <client>`, custom-or-default fallback, non-recursive .nosilo).
# Runs standalone or sourced from test.sh.
ac_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  ac_standalone=1
  set -uo pipefail
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

ac_root="$(mktemp -d "${TMPDIR:-/tmp}/siloai-t150-t151.XXXXXX")"
ac_root="$(cd "$ac_root" && pwd -P)"
ac_host="$ac_root/host"
ac_proj1="$ac_root/proj-src"
ac_proj2="$ac_root/proj-dst"
ac_proj3="$ac_root/proj-declined"
ac_adhoc="$ac_root/adhoc"
ac_bin="$ac_root/bin"

mkdir -p "$ac_host/.config/siloai" "$ac_host/.local/state/siloai/scopes" \
  "$ac_proj1/.silo" "$ac_proj1/.silo-home/.claude" "$ac_proj1/.silo-home/.local/share/opencode" \
  "$ac_proj1/.silo-home/.cline/data" "$ac_proj1/.silo-home/.config/myagent/cache" \
  "$ac_adhoc/parent/child" "$ac_bin"

# Seed source silo credentials (known + generic XDG/dotfile custom agents + sqlite DB)
printf '{"token":"secret-claude-123"}\n' > "$ac_proj1/.silo-home/.claude/.credentials.json"
printf '{"key":"secret-opencode-456"}\n' > "$ac_proj1/.silo-home/.local/share/opencode/auth.json"
printf '{"secret":"secret-cline-789"}\n' > "$ac_proj1/.silo-home/.cline/data/secrets.json"
printf 'custom-session\n' > "$ac_proj1/.silo-home/.config/myagent/state.bin"
# ticket-201: vibe keeps its API key in .vibe/.env; config.toml and caches are not credentials
mkdir -p "$ac_proj1/.silo-home/.vibe"
printf 'MISTRAL_API_KEY=secret-vibe-201\n' > "$ac_proj1/.silo-home/.vibe/.env"; chmod 600 "$ac_proj1/.silo-home/.vibe/.env"
printf 'active_model = "x"\n' > "$ac_proj1/.silo-home/.vibe/config.toml"
printf 'skip-cache\n' > "$ac_proj1/.silo-home/.config/myagent/cache/tmp.dat"
chmod 600 "$ac_proj1/.silo-home/.claude/.credentials.json" \
  "$ac_proj1/.silo-home/.local/share/opencode/auth.json" \
  "$ac_proj1/.silo-home/.cline/data/secrets.json"
python3 - <<'PY' "$ac_proj1/.silo-home/.config/myagent/tokens.db"
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("PRAGMA journal_mode=WAL")
conn.execute("CREATE TABLE t(k TEXT, v TEXT)")
conn.execute("INSERT INTO t VALUES ('tok', 'secret-sql')")
conn.commit()
conn.close()
PY

# WHY: the launcher mounts a project home only for a tree with .silo/silo.yaml, so clone targets need one.
ac_tree() {
  mkdir -p "$1/.silo"; chmod 700 "$1/.silo"
  printf 'version: 1\nworkspace: cwd\n%s' "${2:-}" > "$1/.silo/silo.yaml"; chmod 600 "$1/.silo/silo.yaml"
}
ac_tree "$ac_proj1"

ac_silo() {
  env -u SILOAI_IMAGE -u SILOAI_LAYER -u SILOAI_DATA_PROFILE -u SILOAI_CONFIG \
    HOME="$ac_host" XDG_STATE_HOME="$ac_host/.local/state" \
    SILOAI_AUTH_SCAN_ROOTS="$ac_root" "$REPO/silo" "$@"
}

# --- ticket-150: auth list / clone / status / custom paths / init ---
out="$(ac_silo auth list 2>&1)"; rc=$?
assert_eq       "auth list: exit 0" "0" "$rc"
assert_contains "auth list: finds source project" "$out" "$ac_proj1"
assert_contains "auth list: finds generic opencode auth.json" "$out" ".local/share/opencode/auth.json"
assert_contains "auth list: finds generic cline secrets.json" "$out" ".cline/data/secrets.json"

ac_tree "$ac_proj2"
mkdir -p "$ac_proj2/.silo-home"
chmod 700 "$ac_proj2/.silo-home"
out="$(ac_silo auth clone "$ac_proj1" "$ac_proj2" 2>&1)"; rc=$?
assert_eq       "auth clone non-TTY without --yes: exit 2" "2" "$rc"
assert_contains "auth clone non-TTY: refuses without --yes" "$out" "without --yes"

out="$(ac_silo auth clone "$ac_proj1" "$ac_proj2" --yes 2>&1)"; rc=$?
assert_eq       "auth clone --yes: exit 0" "0" "$rc"
assert_eq       "auth clone: claude credentials copied" "1" "$([ -f "$ac_proj2/.silo-home/.claude/.credentials.json" ] && echo 1 || echo 0)"
assert_eq       "auth clone: opencode auth copied" "1" "$([ -f "$ac_proj2/.silo-home/.local/share/opencode/auth.json" ] && echo 1 || echo 0)"
assert_eq       "auth clone: cline secrets copied" "1" "$([ -f "$ac_proj2/.silo-home/.cline/data/secrets.json" ] && echo 1 || echo 0)"
assert_contains "auth list: finds vibe's .env login file" "$(ac_silo auth list 2>&1)" ".vibe/.env"
assert_eq       "auth clone: vibe key file copied" "MISTRAL_API_KEY=secret-vibe-201" "$(cat "$ac_proj2/.silo-home/.vibe/.env" 2>/dev/null)"
assert_eq       "auth clone: vibe key file is 0600" "600" "$(stat -c '%a' "$ac_proj2/.silo-home/.vibe/.env" 2>/dev/null)"
assert_eq       "auth clone: vibe config is not a credential" "0" "$([ -e "$ac_proj2/.silo-home/.vibe/config.toml" ] && echo 1 || echo 0)"
assert_eq       "auth clone: provenance has no vibe key value" "0" "$(grep -q 'secret-vibe-201' "$ac_proj2/.silo/auth-source.json" && echo 1 || echo 0)"
assert_eq       "auth clone: target file is not a symlink" "0" "$([ ! -L "$ac_proj2/.silo-home/.claude/.credentials.json" ] && echo 0 || echo 1)"
assert_eq       "auth clone: restrictive file mode 600" "600" "$(stat -c '%a' "$ac_proj2/.silo-home/.claude/.credentials.json")"
assert_eq       "auth clone: restrictive dir mode 700" "700" "$(stat -c '%a' "$ac_proj2/.silo-home/.claude")"
assert_eq       "auth clone: provenance recorded" "1" "$([ -f "$ac_proj2/.silo/auth-source.json" ] && echo 1 || echo 0)"
assert_eq       "auth clone: provenance has no secret values" "0" "$(grep -q 'secret-claude-123' "$ac_proj2/.silo/auth-source.json" && echo 1 || echo 0)"
assert_eq       "auth clone: stdout/log has no secret values" "0" "$(grep -q 'secret-claude-123' <<<"$out" && echo 1 || echo 0)"

out="$(ac_silo auth status "$ac_proj2" 2>&1)"; rc=$?
assert_eq       "auth status: exit 0" "0" "$rc"
assert_contains "auth status: shows cloned_from" "$out" "cloned from $ac_proj1"

# --path with sqlite WAL backup & --agent-dir
out="$(ac_silo auth clone "$ac_proj1" "$ac_proj2" --yes --path .config/myagent/tokens.db --agent-dir myagent 2>&1)"; rc=$?
assert_eq       "auth clone --path + --agent-dir: exit 0" "0" "$rc"
assert_eq       "auth clone --path: sqlite db copied" "1" "$([ -f "$ac_proj2/.silo-home/.config/myagent/tokens.db" ] && echo 1 || echo 0)"
assert_eq       "auth clone --agent-dir: state.bin copied" "1" "$([ -f "$ac_proj2/.silo-home/.config/myagent/state.bin" ] && echo 1 || echo 0)"
assert_eq       "auth clone --agent-dir: cache skipped" "0" "$([ -e "$ac_proj2/.silo-home/.config/myagent/cache/tmp.dat" ] && echo 1 || echo 0)"
sql_val="$(python3 -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("SELECT v FROM t").fetchone()[0])' "$ac_proj2/.silo-home/.config/myagent/tokens.db")"
assert_eq       "auth clone --path: sqlite content intact" "secret-sql" "$sql_val"

# scoped silo cloning
(cd "$ac_adhoc/parent" && ac_silo auth clone "$ac_proj1" . --agent claude --yes >/dev/null 2>&1); rc=$?
assert_eq       "auth clone into scoped target: exit 0" "0" "$rc"
out="$(cd "$ac_adhoc/parent" && ac_silo auth status . --agent claude 2>&1)"
assert_contains "auth status scoped: shows cloned_from" "$out" "cloned from $ac_proj1"

# silo init interactive warning + decline vs accept
mkdir -p "$ac_proj3"
out="$(cd "$ac_proj3" && ac_silo init --no-auth-prompt 2>&1)"; rc=$?
assert_eq       "silo init --no-auth-prompt: exit 0" "0" "$rc"
assert_eq       "silo init declined/no-prompt: no auth-source.json" "0" "$([ ! -e "$ac_proj3/.silo/auth-source.json" ] && echo 0 || echo 1)"

ac_init_pty="$ac_root/proj-pty"
mkdir -p "$ac_init_pty"
pty_out="$(python3 - <<'PY' "$REPO/silo" "$ac_init_pty" "$ac_host" "$ac_root"
import os, pty, select, subprocess, sys

silo_bin, cwd, home, scan_root = sys.argv[1:5]
master, slave = pty.openpty()
env = os.environ.copy()
for k in ("SILOAI_IMAGE", "SILOAI_LAYER", "SILOAI_DATA_PROFILE", "SILOAI_CONFIG"):
    env.pop(k, None)
env["HOME"] = home
env["XDG_STATE_HOME"] = f"{home}/.local/state"
env["SILOAI_AUTH_SCAN_ROOTS"] = scan_root

proc = subprocess.Popen([silo_bin, "init"], cwd=cwd, env=env, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
os.close(slave)
buf = b""
sent_choice = False
sent_confirm = False
while True:
    r, _, _ = select.select([master], [], [], 5)
    if not r:
        break
    try:
        chunk = os.read(master, 4096)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
    if not sent_choice and b"Clone credentials from an existing silo?" in buf:
        os.write(master, b"1\n")
        sent_choice = True
    if sent_choice and not sent_confirm and b"Confirm cloning credentials" in buf:
        os.write(master, b"y\n")
        sent_confirm = True
os.close(master)
rc = proc.wait(timeout=10)
print(f"RC={rc}")
print(buf.decode("utf-8", errors="replace"))
PY
)"
assert_contains "silo init interactive: exit 0" "$pty_out" "RC=0"
assert_contains "silo init interactive: shows danger warning" "$pty_out" "WARNING: Cloning credentials"
assert_eq       "silo init interactive: cloned credentials" "1" "$([ -f "$ac_init_pty/.silo-home/.claude/.credentials.json" ] && echo 1 || echo 0)"
assert_eq       "silo init interactive: recorded auth-source.json" "1" "$([ -f "$ac_init_pty/.silo/auth-source.json" ] && echo 1 || echo 0)"

# --- ticket-151: zero-config launch, custom-or-base image fallback, .nosilo ---
# Fake container runtime to test image fallback deterministically
cat > "$ac_bin/podman" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = image ] && [ "${2:-}" = inspect ]; then
  case "${3:-}" in
    siloai-custom-debian:latest)
      [ "${FAKE_HAS_CUSTOM:-0}" = 1 ] && exit 0 || exit 1 ;;
  esac
  exit 1
fi
# WHY: scoped and isolated launches put podman's global --default-mounts-file before `run` (ticket-159).
[ "${1:-}" != --default-mounts-file=/dev/null ] || { echo "FAKE_PODMAN_GLOBAL $1"; shift; }
echo "FAKE_PODMAN $*"
[ "${1:-}" != run ] || echo "FAKE_SILOAI_IMAGE=${SILOAI_IMAGE-unset}"
exit 0
EOF
chmod +x "$ac_bin/podman"
ac_custom_img="$(sed -n 's/^    \(.*\))$/\1/p' "$ac_bin/podman")"

img_with_custom="$(env -u SILOAI_LAYER -u SILOAI_IMAGE PATH="$ac_bin:$PATH" FAKE_HAS_CUSTOM=1 SILOAI_RUNTIME=podman SILOAI_CONFIG=/nonexistent \
  bash -c '. "$1/lib/common.sh"; SILOAI_DISTRO=debian siloai_adhoc_image' _ "$REPO")"
assert_eq "adhoc image: prefers custom when present" "$ac_custom_img" "$img_with_custom"

img_no_custom="$(env -u SILOAI_LAYER -u SILOAI_IMAGE PATH="$ac_bin:$PATH" FAKE_HAS_CUSTOM=0 SILOAI_RUNTIME=podman SILOAI_CONFIG=/nonexistent \
  bash -c '. "$1/lib/common.sh"; SILOAI_DISTRO=debian siloai_adhoc_image' _ "$REPO")"
assert_eq "adhoc image: falls back to base when custom absent" "siloai-debian:latest" "$img_no_custom"

img_explicit_base="$(PATH="$ac_bin:$PATH" FAKE_HAS_CUSTOM=1 SILOAI_RUNTIME=podman SILOAI_CONFIG=/nonexistent \
  bash -c '. "$1/lib/common.sh"; SILOAI_LAYER=base SILOAI_DISTRO=debian siloai_adhoc_image' _ "$REPO")"
assert_eq "adhoc image: respects explicit SILOAI_LAYER=base" "siloai-debian:latest" "$img_explicit_base"

ac_layer_cfg="$ac_root/layer-base.toml"
printf '[defaults]\nlayer = "base"\n' > "$ac_layer_cfg"
img_cfg_base="$(env -u SILOAI_LAYER -u SILOAI_IMAGE PATH="$ac_bin:$PATH" FAKE_HAS_CUSTOM=1 SILOAI_RUNTIME=podman \
  SILOAI_CONFIG="$ac_layer_cfg" bash -c '. "$1/lib/common.sh"; SILOAI_DISTRO=debian siloai_adhoc_image' _ "$REPO")"
assert_eq "adhoc image: [defaults].layer = base is a pin even with a local custom image" "siloai-debian:latest" "$img_cfg_base"

# WHY: zero-config launches must not see the caller's image, layer, profile, print, prompt or config settings.
ac_zhome="$ac_root/zc-home"; (umask 077; mkdir -p "$ac_zhome/.local/state")
ac_zc=( env -u SILOAI_IMAGE -u SILOAI_LAYER -u SILOAI_DATA_PROFILE -u SILOAI_DRYRUN -u SILOAI_PRINT
  -u SILOAI_NO_INIT_PROMPT -u SILOAI_VARIANT -u SILOAI_ISOLATED -u SILOAI_DISTRO -u SILOAI_DEBUG
  HOME="$ac_zhome" XDG_STATE_HOME="$ac_zhome/.local/state" SILOAI_CONFIG="$ac_root/absent.toml"
  SILOAI_AUTH_SCAN_ROOTS="$ac_root/noscan" PATH="$ac_bin:$PATH" SILOAI_RUNTIME=podman )
ac_pty() { local cwd="$1"; shift; python3 "$T_HERE/pty_run.py" --cwd "$cwd" --timeout 60 "$@"; }
ac_has() { [ -e "$1" ] && echo 1 || echo 0; }

# Zero-config dry-run launch does not spawn silo.yaml
out="$(cd "$ac_adhoc/parent/child" && "${ac_zc[@]}" SILOAI_DRYRUN=1 "$REPO/silo" c -- --version 2>&1)"; rc=$?
assert_eq       "zero-config dry-run: exit 0" "0" "$rc"
assert_eq       "zero-config dry-run: no silo.yaml created" "0" "$([ ! -e "$ac_adhoc/parent/child/.silo/silo.yaml" ] && echo 0 || echo 1)"


# --- ticket-217: silo auth login <agent>... (dry run plans `silo shell -- -c <login>`; no secret value is printed) ---
ac_lg_dir="$ac_adhoc/parent/child"
ac_lg() { (cd "$ac_lg_dir" && "${ac_zc[@]}" SILOAI_DRYRUN=1 "$@" </dev/null 2>&1); }
ac_lg_cfg="$ac_root/login-none.toml"; : > "$ac_lg_cfg"
ac_lg_envf="$ac_root/login-secrets.env"; (umask 077; printf 'MISTRAL_API_KEY=lg-secret-mistral\nCLAUDE_CODE_OAUTH_TOKEN=lg-secret-claude\n' > "$ac_lg_envf")
ac_lg_cfg_f="$ac_root/login-file.toml"; printf '[defaults]\ndata_env_file = "%s"\n' "$ac_lg_envf" > "$ac_lg_cfg_f"
ac_lg_cfg_e="$ac_root/login-env.toml"; printf '[agent.vibe]\ndata_env = "MISTRAL_API_KEY"\n[agent.claude]\ndata_env = "CLAUDE_CODE_OAUTH_TOKEN"\n' > "$ac_lg_cfg_e"
chmod 600 "$ac_lg_cfg" "$ac_lg_cfg_f" "$ac_lg_cfg_e"
for ac_lg_case in "codex|codex login --device-auth" "cx|codex login --device-auth" "agy|agy login" "a|agy login" \
                  "gh|gh auth login" "pi|pi" "vibe|vibe" "v|vibe" "claude|claude auth login" "c|claude auth login"; do
  out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg" "$REPO/silo" auth login "${ac_lg_case%%|*}")"; rc=$?
  assert_eq       "auth login ${ac_lg_case%%|*}: exit 0" "0" "$rc"
  assert_contains "auth login ${ac_lg_case%%|*}: plans the shell login" "$out" "run.sh shell -c ${ac_lg_case#*|}"
done
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg" "$REPO/silo" auth login pi)"
assert_contains "auth login pi: prints the /login hint" "$out" "run /login (or /login tinfoil) inside pi"
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg" "$REPO/silo" auth login codex gh)"
assert_contains "auth login codex gh: plans codex" "$out" "run.sh shell -c codex login --device-auth"
assert_contains "auth login codex gh: plans gh" "$out" "run.sh shell -c gh auth login"
ac_lg_cfg_k="$ac_root/login-keyring.toml"; printf '[defaults]\ndata_keyring = "MISTRAL_API_KEY=service:lg,username:lg CLAUDE_CODE_OAUTH_TOKEN=service:lg,username:lg2"\n' > "$ac_lg_cfg_k"
chmod 600 "$ac_lg_cfg_k"
ac_lg_proj="$ac_root/lg-proj"; ac_tree "$ac_lg_proj" $'home_mode: per-agent\nvariants:\n  ci:\n    data_env: []\n  keep: {}\n'
mkdir -p "$ac_lg_proj/work"
ac_lg_dir_save="$ac_lg_dir"; ac_lg_dir="$ac_lg_proj/work"
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg" "$REPO/silo" auth login @ci codex)"; rc=$?
assert_eq       "auth login @variant in a project tree: exit 0" "0" "$rc"
assert_contains "auth login @variant: the variant reaches the launcher" "$out" "--variant ci"
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg" SILOAI_VARIANT=ci "$REPO/silo" auth login codex)"; rc=$?
assert_eq       "auth login SILOAI_VARIANT in a project tree: exit 0" "0" "$rc"
assert_contains "auth login SILOAI_VARIANT: plans the login" "$out" "run.sh shell -c codex login --device-auth"
assert_contains "auth login SILOAI_VARIANT: the variant reaches the plan" "$out" "variant=ci"
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg" "$REPO/silo" auth login codex)"; rc=$?
assert_eq       "auth login per-agent home: exit 0" "0" "$rc"
assert_contains "auth login per-agent home: codex login lands in agent-codex" "$out" ".silo-homes/agent-codex"
assert_absent   "auth login per-agent home: not agent-shell" "$out" "agent-shell"
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg_e" "$REPO/silo" auth login @keep vibe)"; rc=$?
assert_eq       "auth login variant keeps data_env: exit 0" "0" "$rc"
assert_contains "auth login variant keeps data_env: grant skips" "$out" "MISTRAL_API_KEY is already provided"
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg_e" "$REPO/silo" auth login @ci vibe)"; rc=$?
assert_eq       "auth login variant data_env []: exit 0" "0" "$rc"
assert_absent   "auth login variant data_env []: no skip note" "$out" "already provided"
assert_contains "auth login variant data_env []: logs in" "$out" "shell -c vibe"
ac_lg_dir="$ac_lg_dir_save"
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg_e" SILOAI_DATA_PROFILE=legacy "$REPO/silo" auth login vibe)"
assert_absent   "auth login legacy profile: the grant does not skip" "$out" "already provided"
ac_lg_bin="$ac_root/lg-bin"; mkdir -p "$ac_lg_bin"
printf '#!/bin/sh\necho lg-secret-keyring\n' > "$ac_lg_bin/secret-tool"; chmod +x "$ac_lg_bin/secret-tool"
out="$(ac_lg env PATH="$ac_lg_bin:$PATH" SILOAI_CONFIG="$ac_lg_cfg_k" "$REPO/silo" auth login vibe)"; rc=$?
assert_eq       "auth login data_keyring grant: exit 0" "0" "$rc"
assert_contains "auth login data_keyring grant: skips" "$out" "MISTRAL_API_KEY is already provided"
assert_absent   "auth login data_keyring grant: no value" "$out" "lg-secret-keyring"
out="$(cd "$REPO" && "${ac_zc[@]}" SILOAI_DRYRUN=1 SILOAI_CONFIG="$ac_lg_cfg" bash silo auth login codex </dev/null 2>&1)"; rc=$?
assert_eq       "auth login via a bare relative path: exit 0" "0" "$rc"
assert_contains "auth login via a bare relative path: plans the login" "$out" "run.sh shell -c codex login --device-auth"
for ac_lg_a in "vibe|MISTRAL_API_KEY|lg-secret-mistral" "claude|CLAUDE_CODE_OAUTH_TOKEN|lg-secret-claude"; do
  IFS='|' read -r ac_a ac_n ac_v <<< "$ac_lg_a"
  for ac_lg_c in "$ac_lg_cfg_f" "$ac_lg_cfg_e"; do
    out="$(ac_lg env SILOAI_CONFIG="$ac_lg_c" "$REPO/silo" auth login "$ac_a")"; rc=$?
    assert_eq       "auth login $ac_a granted ($(basename "$ac_lg_c")): exit 0" "0" "$rc"
    assert_contains "auth login $ac_a granted: names the grant" "$out" "$ac_n is already provided by host config"
    assert_absent   "auth login $ac_a granted: no launch" "$out" "run.sh shell"
    assert_absent   "auth login $ac_a granted: no secret value" "$out" "$ac_v"
    out="$(ac_lg env SILOAI_CONFIG="$ac_lg_c" "$REPO/silo" auth login "$ac_a" --force)"
    assert_contains "auth login $ac_a --force: launches the login" "$out" "run.sh shell -c"
    assert_absent   "auth login $ac_a --force: no secret value" "$out" "$ac_v"
  done
done
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg" "$REPO/silo" auth login nonesuch)"; rc=$?
assert_eq       "auth login nonesuch: exit 2" "2" "$rc"
assert_contains "auth login nonesuch: names the supported agents" "$out" "supported: codex agy gh pi vibe claude"
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg" "$REPO/silo" auth login)"; rc=$?
assert_eq       "auth login (bare): exit 2" "2" "$rc"
assert_contains "auth login (bare): prints usage" "$out" "usage: silo auth login"
out="$(ac_lg env SILOAI_CONFIG="$ac_lg_cfg" "$REPO/silo" auth login --help)"; rc=$?
assert_eq       "auth login --help: exit 0" "0" "$rc"
assert_contains "auth login --help: prints usage" "$out" "agents: codex"

# End to end through run.sh: the ad-hoc image reaches the runner; a project tree launch gets none.
mkdir -p "$ac_adhoc/e2e"
out="$(cd "$ac_adhoc/e2e" && "${ac_zc[@]}" FAKE_HAS_CUSTOM=1 "$REPO/silo" c -- --version </dev/null 2>&1)"; rc=$?
assert_eq       "zero-config launch via run.sh: exit 0" "0" "$rc"
assert_contains "zero-config launch via run.sh: runner sees the ad-hoc SILOAI_IMAGE" "$out" "FAKE_SILOAI_IMAGE=$ac_custom_img"
assert_contains "zero-config launch via run.sh: container runs the ad-hoc image" "$out" " $ac_custom_img claude"
out="$(cd "$ac_adhoc/e2e" && "${ac_zc[@]}" FAKE_HAS_CUSTOM=0 "$REPO/silo" c -- --version </dev/null 2>&1)"
assert_contains "zero-config launch via run.sh: base image without a local custom one" "$out" "FAKE_SILOAI_IMAGE=siloai-debian:latest"

# Dry runs through the runner. WHY: silo finds run.sh beside its own resolved path, so a copy of silo in a
# directory of links to the checkout reaches a run.sh wrapper that reports the SILOAI_IMAGE silo handed over
# and continues into the real runner's dry run.
ac_shim="$ac_root/silo-shim"; mkdir -p "$ac_shim"
for ac_e in "$REPO"/* "$REPO"/.[!.]*; do
  case "${ac_e##*/}" in silo|run.sh|'.[!.]*') ;; *) ln -s "$ac_e" "$ac_shim/${ac_e##*/}" ;; esac
done
cp "$REPO/silo" "$ac_shim/silo"
printf '#!/usr/bin/env bash
printf "RUNNER_SILOAI_IMAGE=%%s\\n" "${SILOAI_IMAGE-unset}" >&2
SILOAI_DRYRUN=1 exec %q "$@"
' \
  "$REPO/run.sh" > "$ac_shim/run.sh"
chmod +x "$ac_shim/run.sh"
out="$(cd "$ac_adhoc/e2e" && "${ac_zc[@]}" FAKE_HAS_CUSTOM=1 "$ac_shim/silo" c -- --version </dev/null 2>&1)"; rc=$?
assert_eq       "zero-config dry run via run.sh: exit 0" "0" "$rc"
assert_contains "zero-config dry run via run.sh: runner receives the ad-hoc SILOAI_IMAGE" "$out" "RUNNER_SILOAI_IMAGE=$ac_custom_img"
assert_contains "zero-config dry run via run.sh: runner plans the ad-hoc image" "$out" " $ac_custom_img claude"
assert_absent   "zero-config dry run via run.sh: nothing is run" "$out" "FAKE_PODMAN run"
ac_e2e_tree="$ac_root/proj-e2e"; ac_tree "$ac_e2e_tree"; mkdir -p "$ac_e2e_tree/repo"
out="$(cd "$ac_e2e_tree/repo" && "${ac_zc[@]}" FAKE_HAS_CUSTOM=1 SILOAI_DRYRUN=1 "$ac_shim/silo" c -- --version </dev/null 2>&1)"; rc=$?
assert_eq       "project tree dry run via run.sh: exit 0" "0" "$rc"
assert_contains "project tree dry run via run.sh: runner receives no SILOAI_IMAGE" "$out" "RUNNER_SILOAI_IMAGE=unset"
assert_contains "project tree dry run via run.sh: runner planned the host-layer image" "$out" " siloai-debian:latest claude"
assert_absent   "project tree dry run via run.sh: no ad-hoc image" "$out" "$ac_custom_img"

# Regression checks from PR/security review:
# 1. Interactive silo init rejects '0' (must not index sources[-1])
ac_init_zero="$ac_root/proj-zero"
mkdir -p "$ac_init_zero"
zero_out="$(python3 - <<'PY' "$REPO/silo" "$ac_init_zero" "$ac_host" "$ac_root"
import os, pty, select, subprocess, sys

silo_bin, cwd, home, scan_root = sys.argv[1:5]
master, slave = pty.openpty()
env = os.environ.copy()
for k in ("SILOAI_IMAGE", "SILOAI_LAYER", "SILOAI_DATA_PROFILE", "SILOAI_CONFIG"):
    env.pop(k, None)
env["HOME"] = home
env["XDG_STATE_HOME"] = f"{home}/.local/state"
env["SILOAI_AUTH_SCAN_ROOTS"] = scan_root

proc = subprocess.Popen([silo_bin, "init"], cwd=cwd, env=env, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
os.close(slave)
buf = b""
sent = False
while True:
    r, _, _ = select.select([master], [], [], 5)
    if not r:
        break
    try:
        chunk = os.read(master, 4096)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
    if not sent and b"Clone credentials from an existing silo?" in buf:
        os.write(master, b"0\n")
        sent = True
os.close(master)
proc.wait(timeout=10)
print(buf.decode("utf-8", errors="replace"))
PY
)"
assert_contains "silo init interactive: '0' rejected as invalid selection" "$zero_out" "invalid selection"
assert_eq       "silo init interactive: '0' does not clone credentials" "0" "$([ ! -e "$ac_init_zero/.silo/auth-source.json" ] && echo 0 || echo 1)"

# 2. Intermediate symlink in source is rejected for SQLite --path
ac_sym_src="$ac_root/proj-sym"
mkdir -p "$ac_sym_src/.silo" "$ac_sym_src/.silo-home"
ln -s "$ac_proj1/.silo-home/.config" "$ac_sym_src/.silo-home/.config"
out="$(ac_silo auth clone "$ac_sym_src" "$ac_proj2" --yes --path .config/myagent/tokens.db 2>&1)"; rc=$?
assert_eq       "auth clone --path: intermediate symlink rejected" "2" "$rc"

# 3. Stale -wal/-shm in target cleaned on SQLite re-clone, and absolute auth_paths ignored
touch "$ac_proj2/.silo-home/.config/myagent/tokens.db-wal" "$ac_proj2/.silo-home/.config/myagent/tokens.db-shm"
printf '[defaults]\nauth_paths = "/etc/passwd"\nauth_paths_extra = ".config/myagent/state.bin"\n' > "$ac_host/.config/siloai/config.toml"
chmod 600 "$ac_host/.config/siloai/config.toml"
out="$(ac_silo auth clone "$ac_proj1" "$ac_proj2" --yes --path .config/myagent/tokens.db 2>&1)"; rc=$?
assert_eq       "auth clone --path re-clone: exit 0" "0" "$rc"
assert_eq       "auth clone --path re-clone: stale -wal removed" "0" "$([ ! -e "$ac_proj2/.silo-home/.config/myagent/tokens.db-wal" ] && echo 0 || echo 1)"
assert_eq       "auth clone --path re-clone: stale -shm removed" "0" "$([ ! -e "$ac_proj2/.silo-home/.config/myagent/tokens.db-shm" ] && echo 0 || echo 1)"
assert_eq       "auth clone: /etc/passwd in auth_paths not cloned" "0" "$([ ! -e "$ac_proj2/.silo-home/etc/passwd" ] && echo 0 || echo 1)"

# The zero-config prompt needs a terminal: piped input is never read as an answer, whatever the environment.
out="$(cd "$ac_adhoc/parent" && printf 'n\n' | "${ac_zc[@]}" SILOAI_FORCE_INIT_PROMPT=1 "$REPO/silo" c -- --version 2>&1)"
assert_absent   "prompt: piped stdin never prompts" "$out" "no .silo/silo.yaml found"
assert_eq       "prompt: piped answer writes no .nosilo" "0" "$(ac_has "$ac_adhoc/parent/.nosilo")"

# Non-recursive .nosilo, driven through a real pseudo-terminal.
out="$(ac_pty "$ac_adhoc/parent" --expect 'Choice [i/r/n]' --send n -- "${ac_zc[@]}" "$REPO/silo" c -- --version)"
assert_contains "prompt (pty): shown in an uninitialized directory" "$out" "no .silo/silo.yaml found"
assert_eq       ".nosilo written in exact directory when declined with n" "1" "$(ac_has "$ac_adhoc/parent/.nosilo")"
assert_eq       "no silo.yaml created when .nosilo written" "0" "$(ac_has "$ac_adhoc/parent/.silo/silo.yaml")"
assert_contains "prompt (pty) n: the ad-hoc launch continues" "$out" "FAKE_PODMAN run"

# .nosilo in parent MUST NOT suppress prompt in child
out_child="$(ac_pty "$ac_adhoc/parent/child" --expect 'Choice [i/r/n]' --send r -- "${ac_zc[@]}" "$REPO/silo" c -- --version)"
assert_contains ".nosilo is non-recursive (parent does not suppress child)" "$out_child" "no .silo/silo.yaml found"
assert_eq       "child choice r does not write .nosilo" "0" "$(ac_has "$ac_adhoc/parent/child/.nosilo")"
assert_contains "prompt (pty) r: the ad-hoc launch continues" "$out_child" "FAKE_PODMAN run"

# Unrecognized answers are asked again instead of falling through to an ad-hoc launch; empty input means r.
out="$(ac_pty "$ac_adhoc/parent/child" --expect 'Choice [i/r/n]' --send maybe --expect 'Choice [i/r/n]' --send '' \
  -- "${ac_zc[@]}" "$REPO/silo" c -- --version)"
assert_contains "prompt (pty): an unrecognized answer is reported" "$out" "unrecognized choice 'maybe'"
assert_eq       "prompt (pty): an unrecognized answer asks again" "2" "$(printf '%s\n' "$out" | grep -c 'Choice \[i/r/n\]')"
assert_contains "prompt (pty): empty answer runs ad-hoc" "$out" "FAKE_PODMAN run"
assert_eq       "prompt (pty): empty answer writes no .nosilo" "0" "$(ac_has "$ac_adhoc/parent/child/.nosilo")"
out="$(ac_pty "$ac_adhoc/parent/child" --eof -- "${ac_zc[@]}" "$REPO/silo" c -- --version)"
assert_contains "prompt (pty): end of input runs ad-hoc" "$out" "FAKE_PODMAN run"

# Print mode never prompts, whether selected by `silo p` or by SILOAI_PRINT=1.
out="$(ac_pty "$ac_adhoc/parent/child" --eof -- "${ac_zc[@]}" SILOAI_PRINT=1 "$REPO/silo" c -- hello)"
assert_absent   "prompt (pty): SILOAI_PRINT=1 never prompts" "$out" "no .silo/silo.yaml found"
assert_contains "prompt (pty): SILOAI_PRINT=1 still launches in print mode" "$out" "claude --dangerously-skip-permissions -p hello"
out="$(ac_pty "$ac_adhoc/parent/child" --eof -- "${ac_zc[@]}" "$REPO/silo" p c -- hello)"
assert_absent   "prompt (pty): silo p never prompts" "$out" "no .silo/silo.yaml found"
assert_contains "prompt (pty): silo p launches in print mode" "$out" "claude --dangerously-skip-permissions -p hello"
out="$(ac_pty "$ac_adhoc/parent/child" --eof -- "${ac_zc[@]}" SILOAI_NO_INIT_PROMPT=1 "$REPO/silo" c -- --version)"
assert_absent   "prompt (pty): SILOAI_NO_INIT_PROMPT=1 never prompts" "$out" "no .silo/silo.yaml found"

# [i] outside Git: init $PWD, print the next steps and stop instead of launching an unbuilt project.
ac_zi="$ac_root/zc-init"; mkdir -p "$ac_zi"
out="$(ac_pty "$ac_zi" --expect 'Choice [i/r/n]' --send i --eof -- "${ac_zc[@]}" "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "prompt (pty) i: exit 0" "0" "$rc"
assert_contains "prompt (pty) i: shows the init destination" "$out" "silo init will create $ac_zi/.silo/"
assert_eq       "prompt (pty) i: silo.yaml created in \$PWD outside Git" "1" "$(ac_has "$ac_zi/.silo/silo.yaml")"
assert_contains "prompt (pty) i: next step silo build" "$out" "silo build"
assert_contains "prompt (pty) i: outside Git, next step workspace: cwd" "$out" "workspace: cwd"
assert_absent   "prompt (pty) i: no launch after init" "$out" "FAKE_PODMAN run"

# [i] inside Git: the destination is the Git root's parent, shown and confirmed first (yes is an alias of i).
ac_zg="$ac_root/zc-git"; mkdir -p "$ac_zg/repo/sub"; git init -q "$ac_zg/repo"
out="$(ac_pty "$ac_zg/repo/sub" --expect 'Choice [i/r/n]' --send yes --expect "Initialize $ac_zg?" --send n \
  -- "${ac_zc[@]}" "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "prompt (pty) i in Git, declined: exit 1" "1" "$rc"
assert_contains "prompt (pty) i in Git: shows the Git root's parent" "$out" "silo init will create $ac_zg/.silo/"
assert_eq       "prompt (pty) i in Git, declined: nothing created" "0" "$(ac_has "$ac_zg/.silo")"
assert_absent   "prompt (pty) i in Git, declined: no launch" "$out" "FAKE_PODMAN run"
out="$(ac_pty "$ac_zg/repo/sub" --expect 'Choice [i/r/n]' --send i --expect "Initialize $ac_zg?" --send y --eof \
  -- "${ac_zc[@]}" "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "prompt (pty) i in Git, confirmed: exit 0" "0" "$rc"
assert_eq       "prompt (pty) i in Git, confirmed: silo.yaml beside the checkout" "1" "$(ac_has "$ac_zg/.silo/silo.yaml")"
assert_eq       "prompt (pty) i in Git, confirmed: nothing inside the checkout" "0" "$(ac_has "$ac_zg/repo/.silo")"
assert_absent   "prompt (pty) i in Git: no workspace: cwd hint" "$out" "workspace: cwd"
assert_contains "prompt (pty) i in Git: next step silo build" "$out" "silo build"

out="$(ac_pty "$ac_zhome" --eof -- "${ac_zc[@]}" "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "prompt (pty) in \$HOME: exit 2" "2" "$rc"
assert_absent   "prompt (pty) in \$HOME: no [i/r/n]" "$out" "Choice [i/r/n]"
assert_contains "prompt (pty) in \$HOME: refused" "$out" "contains the host home $ac_zhome"
assert_eq       "prompt (pty) in \$HOME: nothing created" "0" "$(ac_has "$ac_zhome/.silo")"

ac_silo_noscan() {
  env -u SILOAI_IMAGE -u SILOAI_LAYER -u SILOAI_DATA_PROFILE -u SILOAI_CONFIG -u SILOAI_AUTH_SCAN_ROOTS \
    HOME="$ac_host" XDG_STATE_HOME="$ac_host/.local/state" "$REPO/silo" "$@"
}
rm -f "$ac_host/.config/siloai/config.toml"

ac_perm="$ac_root/proj-perm"; ac_tree "$ac_perm"
mkdir -p "$ac_perm/.silo-home/.claude" "$ac_perm/.silo-home/.cline/data"
chmod 700 "$ac_perm/.silo-home"; chmod 755 "$ac_perm/.silo-home/.claude"; chmod 775 "$ac_perm/.silo-home/.cline"
out="$(ac_silo auth clone "$ac_proj1" "$ac_perm" --yes 2>&1)"; rc=$?
assert_eq       "auth clone: existing 0755 credential dir accepted" "0" "$rc"
assert_eq       "auth clone: group-writable target dir tightened to 0700" "700" "$(stat -c '%a' "$ac_perm/.silo-home/.cline")"

ac_block="$ac_root/proj-block"; ac_tree "$ac_block"
mkdir -p "$ac_block/.silo-home"; chmod 700 "$ac_block/.silo-home"; printf 'x' > "$ac_block/.silo-home/.local"
out="$(ac_silo auth clone "$ac_proj1" "$ac_block" --yes 2>&1)"; rc=$?
assert_eq       "auth clone blocked target: exit 2" "2" "$rc"
assert_contains "auth clone blocked target: names the failing path" "$out" "$ac_block/.silo-home/.local"
assert_eq       "auth clone blocked target: nothing copied before the refusal" "0" "$(ac_has "$ac_block/.silo-home/.claude/.credentials.json")"
assert_eq       "auth clone blocked target: no provenance written" "0" "$(ac_has "$ac_block/.silo/auth-source.json")"

ac_rb="$ac_root/proj-rb"; ac_tree "$ac_rb"; mkdir -p "$ac_rb/.silo-home"; chmod 700 "$ac_rb/.silo-home"
ac_silo auth clone "$ac_proj1" "$ac_rb" --yes >/dev/null 2>&1
printf 'old-claude' > "$ac_rb/.silo-home/.claude/.credentials.json"
ac_prov_before="$(cat "$ac_rb/.silo/auth-source.json")"
mkdir -p "$ac_proj1/.silo-home/.config/bad"; printf 'not a database, but a regular file' > "$ac_proj1/.silo-home/.config/bad/zz.db"
out="$(ac_silo auth clone "$ac_proj1" "$ac_rb" --yes --path .config/bad/zz.db 2>&1)"; rc=$?
rm -rf "$ac_proj1/.silo-home/.config/bad"
assert_eq       "auth clone mid-copy failure: exit 2" "2" "$rc"
assert_eq       "auth clone mid-copy failure: overwritten credential restored" "old-claude" "$(cat "$ac_rb/.silo-home/.claude/.credentials.json")"
assert_eq       "auth clone mid-copy failure: previous provenance restored" "$ac_prov_before" "$(cat "$ac_rb/.silo/auth-source.json")"
assert_eq       "auth clone mid-copy failure: no backup files left" "0" "$(find "$ac_rb/.silo-home" -name '.auth-bak-*' | wc -l)"

ac_obs="$ac_root/proj-obs"; ac_tree "$ac_obs"
mkdir -p "$ac_proj1/.silo-home/.config/zlock"; rm -f "$ac_root/obs.ready"
python3 - "$ac_proj1/.silo-home/.config/zlock/lock.db" "$ac_root/obs.ready" <<'PY' &
import sqlite3, sys, time
conn = sqlite3.connect(sys.argv[1], isolation_level=None)
conn.execute("CREATE TABLE IF NOT EXISTS t(v)")
conn.execute("BEGIN EXCLUSIVE")
open(sys.argv[2], "w").close()
time.sleep(4)
conn.execute("COMMIT")
PY
ac_obs_holder=$!
for _ in $(seq 100); do [ -e "$ac_root/obs.ready" ] && break; sleep 0.1; done
ac_silo auth clone "$ac_proj1" "$ac_obs" --yes --path .config/zlock/lock.db >"$ac_root/obs.out" 2>&1 &
ac_obs_clone=$!
for _ in $(seq 40); do [ -e "$ac_obs/.silo-home/.claude/.credentials.json" ] && break; sleep 0.1; done
ac_obs_mid="$(jq -r .state "$ac_obs/.silo/auth-source.json" 2>/dev/null)"
wait "$ac_obs_clone"; rc=$?
wait "$ac_obs_holder" 2>/dev/null
rm -rf "$ac_proj1/.silo-home/.config/zlock"
assert_eq       "auth clone: a published credential always has in-progress provenance" "in-progress" "$ac_obs_mid"
assert_eq       "auth clone after a blocked source: exit 0" "0" "$rc"
assert_eq       "auth clone after a blocked source: provenance complete" "complete" "$(jq -r .state "$ac_obs/.silo/auth-source.json" 2>/dev/null)"
out="$(ac_silo auth status "$ac_obs" 2>&1)"
assert_contains "auth status after the clone: cloned" "$out" "cloned from $ac_proj1"

printf '{"version":1,"mode":"copy","state":"in-progress","cloned_from":"x","cloned_at":"t","files":["a"]}\n' > "$ac_rb/.silo/auth-source.json"
out="$(ac_silo auth status "$ac_rb" 2>&1)"
assert_contains "auth status: reports an in-progress clone" "$out" "in-progress"
printf '{"version":1}\n' > "$ac_rb/.silo/auth-source.json"
out="$(ac_silo auth status "$ac_rb" 2>&1)"; rc=$?
assert_eq       "auth status malformed provenance: exit 2" "2" "$rc"
assert_contains "auth status malformed provenance: names the problem" "$out" "invalid auth provenance"
assert_eq       "auth status malformed provenance: no traceback" "0" "$(printf '%s' "$out" | grep -c Traceback)"

out="$(ac_silo auth clone "$ac_proj1" "$ac_proj2" 2>&1)"
assert_contains "auth clone: plan lists overwrites before confirmation" "$out" ".claude/.credentials.json (overwrite existing)"
ac_dry="$ac_root/proj-dry"; ac_tree "$ac_dry"
out="$(ac_silo auth clone "$ac_proj1" "$ac_dry" --dry-run 2>&1)"; rc=$?
assert_eq       "auth clone --dry-run: exit 0" "0" "$rc"
assert_contains "auth clone --dry-run: lists planned files" "$out" ".local/share/opencode/auth.json"
assert_eq       "auth clone --dry-run: writes no credential" "0" "$(ac_has "$ac_dry/.silo-home/.claude/.credentials.json")"
assert_eq       "auth clone --dry-run: writes no provenance" "0" "$(ac_has "$ac_dry/.silo/auth-source.json")"

ac_db="$ac_proj2/.silo-home/.config/myagent/tokens.db"
for ac_mode in immediate wal; do
  rm -f "$ac_root/lock.ready"
  python3 - "$ac_db" "$ac_root/lock.ready" "$ac_mode" <<'PY' &
import sqlite3, sys, time
conn = sqlite3.connect(sys.argv[1], isolation_level=None)
if sys.argv[3] == "wal":
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("SELECT count(*) FROM t").fetchone()
else:
    conn.execute("BEGIN IMMEDIATE")
open(sys.argv[2], "w").close()
time.sleep(30)
PY
  ac_lock_pid=$!
  for _ in $(seq 100); do [ -e "$ac_root/lock.ready" ] && break; sleep 0.1; done
  ac_db_before="$(sha256sum "$ac_db")"
  out="$(ac_silo auth clone "$ac_proj1" "$ac_proj2" --yes --path .config/myagent/tokens.db 2>&1)"; rc=$?
  kill "$ac_lock_pid" 2>/dev/null; wait "$ac_lock_pid" 2>/dev/null
  assert_eq       "auth clone sqlite target held open ($ac_mode): exit 2" "2" "$rc"
  assert_contains "auth clone sqlite target held open ($ac_mode): explains" "$out" "in use by another process"
  assert_eq       "auth clone sqlite target held open ($ac_mode): db untouched" "$ac_db_before" "$(sha256sum "$ac_db")"
done

python3 -c 'import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute("UPDATE t SET v = ?", ("secret-sql-2",)); c.commit(); c.close()' "$ac_proj1/.silo-home/.config/myagent/tokens.db"
rm -f "$ac_db-wal"; mkdir "$ac_db-wal"
ac_db_before="$(sha256sum "$ac_db")"; ac_prov_before="$(cat "$ac_proj2/.silo/auth-source.json")"
out="$(ac_silo auth clone "$ac_proj1" "$ac_proj2" --yes --path .config/myagent/tokens.db 2>&1)"; rc=$?
assert_eq       "auth clone sqlite sidecar is a directory: exit 2" "2" "$rc"
assert_contains "auth clone sqlite sidecar is a directory: explains" "$out" "tokens.db-wal is not a regular file"
assert_eq       "auth clone sqlite sidecar is a directory: db untouched" "$ac_db_before" "$(sha256sum "$ac_db")"
assert_eq       "auth clone sqlite sidecar is a directory: provenance untouched" "$ac_prov_before" "$(cat "$ac_proj2/.silo/auth-source.json")"
rmdir "$ac_db-wal"

ac_pa="$ac_root/proj-pa"; ac_tree "$ac_pa" $'home_mode: per-agent\nvariants:\n  iso:\n    home: isolated\n'
mkdir -p "$ac_pa/sub"
out="$(ac_silo auth clone "$ac_proj1" "$ac_pa" --agent c --yes 2>&1)"; rc=$?
assert_eq       "auth clone per-agent: exit 0" "0" "$rc"
ac_pa_home="$(env HOME="$ac_host" "$REPO/dist/silo-core" project_home plan --start "$ac_pa/sub" --home "$ac_host" --agent claude | jq -r .home)"
assert_eq       "auth clone per-agent: launcher home is agent-claude" "$ac_pa/.silo-homes/agent-claude" "$ac_pa_home"
assert_eq       "auth clone per-agent: credential in the launcher's home" "1" "$(ac_has "$ac_pa_home/.claude/.credentials.json")"
assert_eq       "auth clone per-agent: shared .silo-home untouched" "0" "$(ac_has "$ac_pa/.silo-home/.claude/.credentials.json")"
assert_eq       "auth clone per-agent: provenance keyed per home" "1" "$(ac_has "$ac_pa/.silo/auth-source.agent-claude.json")"
out="$(cd "$ac_pa/sub" && ac_silo auth status . --agent claude 2>&1)"
assert_contains "auth status from project subdirectory: project home" "$out" "cloned from $ac_proj1"
out="$(cd "$ac_pa/sub" && ac_silo auth status . --agent codex 2>&1)"
assert_contains "auth status per-agent: other agent keeps separate credentials" "$out" "separate credentials"
out="$(ac_silo auth clone "$ac_proj1" "$ac_pa" --agent claude --variant iso --yes 2>&1)"; rc=$?
assert_eq       "auth clone --variant: exit 0" "0" "$rc"
assert_eq       "auth clone --variant: credential in the variant home" "1" "$(ac_has "$ac_pa/.silo-homes/iso.agent-claude/.claude/.credentials.json")"
out="$(SILOAI_HOME_AGENT=codex ac_silo auth clone "$ac_proj1" "$ac_pa" --yes 2>&1)"; rc=$?
assert_eq       "auth clone SILOAI_HOME_AGENT: exit 0" "0" "$rc"
assert_eq       "auth clone SILOAI_HOME_AGENT: lands in that agent's home" "1" "$(ac_has "$ac_pa/.silo-homes/agent-codex/.claude/.credentials.json")"
out="$(SILOAI_HOME_AGENT=codex ac_silo auth clone "$ac_proj1" "$ac_pa" --agent claude --yes 2>&1)"; rc=$?
assert_eq       "auth clone SILOAI_HOME_AGENT with a named agent: refused like the launcher" "2" "$rc"
assert_contains "auth clone SILOAI_HOME_AGENT with a named agent: explains" "$out" "SILOAI_HOME_AGENT applies to shell"
out="$(ac_silo auth clone "$ac_proj1" "$ac_pa" --yes 2>&1)"; rc=$?
assert_eq       "auth clone per-agent without --agent: exit 2" "2" "$rc"
assert_contains "auth clone per-agent without --agent: asks for --agent" "$out" "--agent"

mkdir -p "$ac_adhoc/ident"
(cd "$ac_adhoc/ident" && SILOAI_DATA_IDENTITY=work ac_silo auth clone "$ac_proj1" . --agent c --yes >/dev/null 2>&1); rc=$?
assert_eq       "auth clone scoped identity: exit 0" "0" "$rc"
ac_scope_home="$("$REPO/dist/silo-core" data_policy --home "$ac_host" --project "$ac_adhoc/ident" --agent claude \
  --identity work --state-root "$ac_host/.local/state/siloai/scopes" | jq -r .state_home)"
assert_eq       "auth clone scoped identity+alias: lands in the launcher's scoped home" "1" "$(ac_has "$ac_scope_home/.claude/.credentials.json")"

printf '[defaults]\ndata_identity = ""\n' > "$ac_host/.config/siloai/config.toml"
chmod 600 "$ac_host/.config/siloai/config.toml"
out="$(cd "$ac_adhoc/ident" && ac_silo auth clone "$ac_proj1" . --agent claude --yes 2>&1)"; rc=$?
assert_eq       "auth clone with empty configured data_identity: refused like the launcher" "2" "$rc"
assert_contains "auth clone with empty configured data_identity: names it" "$out" "data_identity"
rm -f "$ac_host/.config/siloai/config.toml"

out="$(ac_silo auth list 2>&1)"
ac_scoped_id="$(printf '%s\n' "$out" | grep -o '^scoped:[0-9a-f]*' | sed -n '1p')"
out="$(ac_silo auth status "$ac_scoped_id" 2>&1)"; rc=$?
assert_eq       "auth status scoped:<prefix> from auth list: exit 0" "0" "$rc"
assert_contains "auth status scoped:<prefix> from auth list: shows cloned_from" "$out" "cloned from $ac_proj1"
ac_sid="$ac_root/proj-sid"; ac_tree "$ac_sid"
out="$(ac_silo auth clone "$ac_scoped_id" "$ac_sid" --yes 2>&1)"; rc=$?
assert_eq       "auth clone from scoped:<prefix> of auth list: exit 0" "0" "$rc"
assert_eq       "auth clone from scoped:<prefix> of auth list: copied" "1" "$(ac_has "$ac_sid/.silo-home/.claude/.credentials.json")"
mkdir -p "$ac_host/.local/state/siloai/scopes/notahash-0000/home" "$ac_host/.local/state/siloai/scopes/notahash-0000/config"
out="$(ac_silo auth status notahash 2>&1)"; rc=$?
assert_eq       "auth status non-hex scope prefix: exit 2" "2" "$rc"

ac_cfg="$ac_root/proj-cfgonly"; ac_tree "$ac_cfg" $'auth_paths:\n  - ~/.yamlagent/blob.dat\n'
mkdir -p "$ac_cfg/.silo-home/.myapp" "$ac_cfg/.silo-home/.yamlagent"
printf 'cfg' > "$ac_cfg/.silo-home/.myapp/blob.dat"; printf 'yaml' > "$ac_cfg/.silo-home/.yamlagent/blob.dat"
printf '[defaults]\nauth_paths = [\n  ".myapp/blob.dat",\n]\n[agent.claude]\nauth_paths = [".agentonly/x.dat"]\n' > "$ac_host/.config/siloai/config.toml"
chmod 600 "$ac_host/.config/siloai/config.toml"
ac_ag="$ac_root/proj-agentonly"; ac_tree "$ac_ag"; mkdir -p "$ac_ag/.silo-home/.agentonly"
printf 'a' > "$ac_ag/.silo-home/.agentonly/x.dat"
out="$(ac_silo auth list 2>&1)"
ac_cfg_line="$(printf '%s\n' "$out" | grep "^$ac_cfg	")"
assert_contains "auth list: config.toml auth_paths (multiline array) discovered" "$ac_cfg_line" ".myapp/blob.dat"
assert_contains "auth list: silo.yaml auth_paths discovered" "$ac_cfg_line" ".yamlagent/blob.dat"
assert_contains "auth list: [agent.<name>].auth_paths-only source discovered" "$out" "$ac_ag	.agentonly/x.dat"
ac_cfg_dst="$ac_root/proj-cfgdst"; ac_tree "$ac_cfg_dst"
out="$(ac_silo auth clone "$ac_cfg" "$ac_cfg_dst" --yes 2>&1)"; rc=$?
assert_eq       "auth clone configured-only source: exit 0" "0" "$rc"
assert_eq       "auth clone configured-only source: config.toml path copied" "1" "$(ac_has "$ac_cfg_dst/.silo-home/.myapp/blob.dat")"
assert_eq       "auth clone configured-only source: silo.yaml path copied" "1" "$(ac_has "$ac_cfg_dst/.silo-home/.yamlagent/blob.dat")"
ac_iso="$ac_root/proj-isodefault"; ac_tree "$ac_iso" $'variants:\n  iso:\n    home: isolated\ndefault_variant: iso\n'
mkdir -p "$ac_iso/.silo-home/.codex"; printf '{"k":"iso-shared"}' > "$ac_iso/.silo-home/.codex/auth.json"
out="$(ac_silo auth list 2>&1)"
assert_contains "auth list: shared home of an isolated-default project labeled by its path" "$out" "$ac_iso/.silo-home	.codex/auth.json"
ac_iso_dst="$ac_root/proj-isodst"; ac_tree "$ac_iso_dst"
out="$(ac_silo auth clone "$ac_iso/.silo-home" "$ac_iso_dst" --yes 2>&1)"; rc=$?
assert_eq       "auth clone from a listed isolated-default label: copies the listed home" '{"k":"iso-shared"}' "$(cat "$ac_iso_dst/.silo-home/.codex/auth.json" 2>/dev/null)"
rm -f "$ac_host/.config/siloai/config.toml"
ac_bad="$ac_root/proj-badyaml"; ac_tree "$ac_bad" $'auth_paths:\n  - /etc/passwd\n'
out="$(ac_silo auth status "$ac_bad" 2>&1)"; rc=$?
assert_eq       "silo.yaml absolute auth_paths: refused (exit 2)" "2" "$rc"
assert_contains "silo.yaml absolute auth_paths: names the key" "$out" "auth_paths"

ac_deep="$ac_root/group/deep-proj"; ac_tree "$ac_deep"; mkdir -p "$ac_deep/.silo-home/.codex"
printf '{}' > "$ac_deep/.silo-home/.codex/auth.json"
out="$(ac_silo auth list 2>&1)"
assert_contains "auth list: finds a project at depth 2" "$out" "$ac_deep"
ac_pk="$ac_host/Projekty/grp/pk"; ac_tree "$ac_pk"; mkdir -p "$ac_pk/.silo-home/.codex"
printf '{}' > "$ac_pk/.silo-home/.codex/auth.json"
out="$(ac_silo_noscan auth list 2>&1)"
assert_contains "auth list: scans ~/Projekty by default" "$out" "$ac_pk"

printf '[defaults]\ndata_profile = "legacy"\n' > "$ac_host/.config/siloai/config.toml"
chmod 600 "$ac_host/.config/siloai/config.toml"
out="$(cd "$ac_adhoc/ident" && ac_silo auth clone "$ac_proj1" . --agent claude --yes 2>&1)"; rc=$?
assert_eq       "auth clone with legacy data profile: exit 2" "2" "$rc"
assert_contains "auth clone with legacy data profile: explains" "$out" "legacy data profile"
rm -f "$ac_host/.config/siloai/config.toml"
mkdir -p "$ac_proj1/.silo-home/.config/hl"; printf 's' > "$ac_proj1/.silo-home/.config/hl/session.json"
ln "$ac_proj1/.silo-home/.config/hl/session.json" "$ac_root/hl-twin"
out="$(ac_silo auth clone "$ac_proj1" "$ac_proj2" --yes 2>&1)"; rc=$?
assert_eq       "auth clone: hard-linked discovered file does not block the clone" "0" "$rc"
assert_contains "auth clone: hard-linked discovered file skipped with a warning" "$out" "skipping $ac_proj1/.silo-home/.config/hl/session.json"
assert_eq       "auth clone: hard-linked discovered file not copied" "0" "$(ac_has "$ac_proj2/.silo-home/.config/hl/session.json")"
rm -f "$ac_proj1/.silo-home/.config/hl/session.json" "$ac_root/hl-twin"

ac_n7="$ac_root/proj-n7"; mkdir -p "$ac_n7"
out="$(ac_silo init "$ac_n7" --auth-from "$ac_root/missing" --yes 2>&1)"; rc=$?
assert_eq       "silo init --auth-from missing: exit 2" "2" "$rc"
assert_eq       "silo init --auth-from missing: nothing scaffolded" "0" "$(ac_has "$ac_n7/.silo/silo.yaml")"
out="$(ac_silo init "$ac_n7" --auth-from "$ac_proj1" 2>&1 </dev/null)"; rc=$?
assert_eq       "silo init --auth-from non-TTY without --yes: exit 2" "2" "$rc"
assert_eq       "silo init --auth-from non-TTY without --yes: nothing scaffolded" "0" "$(ac_has "$ac_n7/.silo/silo.yaml")"
out="$(ac_silo init "$ac_n7" --auth-from "$ac_proj1" --yes --no-auth-prompt 2>&1)"; rc=$?
assert_eq "silo init --auth-from --yes: succeeds without a TTY" "0" "$rc"
assert "silo init --auth-from --yes: records the source" test -f "$ac_n7/.silo/auth-source.json"
assert "silo init --auth-from --yes: copies the selected credential" cmp -s \
  "$ac_proj1/.silo-home/.claude/.credentials.json" "$ac_n7/.silo-home/.claude/.credentials.json"

ac_n7b="$ac_root/proj-n7b"; mkdir -p "$ac_n7b/.silo-home"; chmod 700 "$ac_n7b/.silo-home"
printf 'x' > "$ac_n7b/.silo-home/.claude"
out="$(ac_silo init "$ac_n7b" --auth-from "$ac_proj1" --yes 2>&1)"; rc=$?
assert_eq       "silo init --auth-from clone failure: exit 2" "2" "$rc"
assert_contains "silo init --auth-from clone failure: prints recovery command" "$out" "retry with: silo auth clone"
assert_eq       "silo init --auth-from clone failure: tree stays initialized" "1" "$(ac_has "$ac_n7b/.silo/silo.yaml")"

# ticket-216: --safe skips the rotating Claude/Codex OAuth files and keeps the rest
ac_sf="$ac_root/proj-safe-src"; ac_tree "$ac_sf"
mkdir -p "$ac_sf/.silo-home/.codex" "$ac_sf/.silo-home/.claude" "$ac_sf/.silo-home/.config/gh"
printf '{"t":"rot-claude"}\n' > "$ac_sf/.silo-home/.claude/.credentials.json"
printf '{"oauthAccount":{}}\n' > "$ac_sf/.silo-home/.claude.json"
printf '{"t":"rot-codex"}\n' > "$ac_sf/.silo-home/.codex/auth.json"
printf 'github.com:\n  oauth_token: gh-safe\n' > "$ac_sf/.silo-home/.config/gh/hosts.yml"
chmod 600 "$ac_sf"/.silo-home/.claude/.credentials.json "$ac_sf"/.silo-home/.claude.json "$ac_sf"/.silo-home/.codex/auth.json "$ac_sf"/.silo-home/.config/gh/hosts.yml
ac_sd="$ac_root/proj-safe-dst"; ac_tree "$ac_sd"
out="$(ac_silo auth clone "$ac_sf" "$ac_sd" --safe --yes 2>&1)"; rc=$?
assert_eq       "auth clone --safe: exit 0" "0" "$rc"
assert_contains "auth clone --safe: names a skipped rotating file" "$out" ".codex/auth.json"
assert_contains "auth clone --safe: recommends CLAUDE_CODE_OAUTH_TOKEN" "$out" "CLAUDE_CODE_OAUTH_TOKEN"
assert_contains "auth clone --safe: recommends codex device auth" "$out" "codex login --device-auth"
assert "auth clone --safe: copies the gh login" cmp -s "$ac_sf/.silo-home/.config/gh/hosts.yml" "$ac_sd/.silo-home/.config/gh/hosts.yml"
assert_eq       "auth clone --safe: no Claude credentials" "0" "$(ac_has "$ac_sd/.silo-home/.claude/.credentials.json")"
assert_eq       "auth clone --safe: no .claude.json" "0" "$(ac_has "$ac_sd/.silo-home/.claude.json")"
assert_eq       "auth clone --safe: no Codex auth" "0" "$(ac_has "$ac_sd/.silo-home/.codex/auth.json")"
ac_so="$ac_root/proj-safe-only"; ac_tree "$ac_so"
mkdir -p "$ac_so/.silo-home/.codex"; printf '{"t":"rot"}\n' > "$ac_so/.silo-home/.codex/auth.json"; chmod 600 "$ac_so/.silo-home/.codex/auth.json"
ac_sd2="$ac_root/proj-safe-dst2"; ac_tree "$ac_sd2"
out="$(ac_silo auth clone "$ac_so" "$ac_sd2" --safe --yes 2>&1)"; rc=$?
assert_eq       "auth clone --safe, only rotating files: exit 0" "0" "$rc"
assert_contains "auth clone --safe, only rotating files: explains" "$out" "nothing safe to clone"
assert_eq       "auth clone --safe, only rotating files: nothing written" "0" "$(ac_has "$ac_sd2/.silo-home/.codex/auth.json")"
ac_sn="$ac_root/proj-safe-init"; mkdir -p "$ac_sn"
out="$(ac_silo init "$ac_sn" --auth-from "$ac_sf" --safe --yes --no-auth-prompt 2>&1)"; rc=$?
assert_eq       "init --auth-from --safe: exit 0" "0" "$rc"
assert "init --auth-from --safe: copies the gh login" cmp -s "$ac_sf/.silo-home/.config/gh/hosts.yml" "$ac_sn/.silo-home/.config/gh/hosts.yml"
assert_eq       "init --auth-from --safe: no Claude credentials" "0" "$(ac_has "$ac_sn/.silo-home/.claude/.credentials.json")"
assert_eq       "init --auth-from --safe: no Codex auth" "0" "$(ac_has "$ac_sn/.silo-home/.codex/auth.json")"
assert_contains "init --auth-from --safe: names skipped files" "$out" ".claude.json"
ac_sno="$ac_root/proj-safe-init-only"; mkdir -p "$ac_sno"
out="$(ac_silo init "$ac_sno" --auth-from "$ac_so" --safe --yes 2>&1)"; rc=$?
assert_eq       "init --auth-from --safe, only rotating: exit 0" "0" "$rc"
assert_contains "init --auth-from --safe, only rotating: names skipped file" "$out" ".codex/auth.json"
assert_eq       "init --auth-from --safe, only rotating: tree initialized" "1" "$(ac_has "$ac_sno/.silo/silo.yaml")"
assert_eq       "init --auth-from --safe, only rotating: nothing cloned" "0" "$(ac_has "$ac_sno/.silo-home/.codex/auth.json")"

ac_ro="$ac_root/proj-ro"; ac_tree "$ac_ro"; mkdir -p "$ac_ro/.silo-home/.local/share/opencode"
chmod 700 "$ac_ro/.silo-home"; chmod 500 "$ac_ro/.silo-home/.local/share/opencode"
out="$(ac_silo auth clone "$ac_proj1" "$ac_ro" --yes 2>&1)"; rc=$?
assert_eq       "auth clone into an owned 0500 dir: exit 2" "2" "$rc"
assert_contains "auth clone into an owned 0500 dir: names it" "$out" "$ac_ro/.silo-home/.local/share/opencode is not writable"
assert_eq       "auth clone into an owned 0500 dir: earlier credential not published" "0" "$(ac_has "$ac_ro/.silo-home/.claude/.credentials.json")"
assert_eq       "auth clone into an owned 0500 dir: no provenance" "0" "$(ac_has "$ac_ro/.silo/auth-source.json")"
chmod 700 "$ac_ro/.silo-home/.local/share/opencode"

ac_sh="$ac_root/proj-sh"; ac_tree "$ac_sh" $'home_mode: per-agent\n'
mkdir -p "$ac_sh/.silo-homes"; chmod 777 "$ac_sh/.silo-homes"
out="$(ac_silo auth clone "$ac_proj1" "$ac_sh" --agent claude 2>&1)"
assert_contains "auth clone per-agent: plan tightens a writable .silo-homes" "$out" "tighten $ac_sh/.silo-homes to 0700"
out="$(ac_silo auth clone "$ac_proj1" "$ac_sh" --agent claude --yes 2>&1)"; rc=$?
assert_eq       "auth clone per-agent: writable .silo-homes accepted" "0" "$rc"
assert_eq       "auth clone per-agent: .silo-homes tightened to 0700" "700" "$(stat -c '%a' "$ac_sh/.silo-homes")"

ac_ov="$ac_root/proj-ov"; mkdir -p "$ac_ov/.silo-home/.x"
printf 'db' > "$ac_ov/.silo-home/.x/a.db"; printf 'wal' > "$ac_ov/.silo-home/.x/a.db-wal"
ac_ov_dst="$ac_root/proj-ovdst"; ac_tree "$ac_ov_dst"
out="$(ac_silo auth clone "$ac_ov" "$ac_ov_dst" --yes --path .x/a.db --path .x/a.db-wal 2>&1)"; rc=$?
assert_eq       "auth clone database plus its sidecar: exit 2" "2" "$rc"
assert_contains "auth clone database plus its sidecar: explains" "$out" "both database .x/a.db and its sidecar(s) .x/a.db-wal"
assert_eq       "auth clone database plus its sidecar: nothing written" "0" "$(ac_has "$ac_ov_dst/.silo-home")"

ac_rootdb="$ac_root/proj-rootdb"; mkdir -p "$ac_rootdb/.silo-home"
python3 -c 'import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute("CREATE TABLE t(v)"); c.execute("INSERT INTO t VALUES (?)", ("root-db",)); c.commit(); c.close()' "$ac_rootdb/.silo-home/top.db"
ac_rootdb_dst="$ac_root/proj-rootdbdst"; ac_tree "$ac_rootdb_dst"
out="$(ac_silo auth clone "$ac_rootdb" "$ac_rootdb_dst" --dry-run --path top.db 2>&1)"; rc=$?
assert_eq       "auth clone root-level db into a fresh home --dry-run: exit 0" "0" "$rc"
assert_contains "auth clone root-level db into a fresh home --dry-run: listed" "$out" "  top.db"
out="$(ac_silo auth clone "$ac_rootdb" "$ac_rootdb_dst" --yes --path top.db 2>&1)"; rc=$?
assert_eq       "auth clone root-level db into a fresh home: exit 0" "0" "$rc"
assert_eq       "auth clone root-level db into a fresh home: content intact" "root-db" "$(python3 -c 'import sqlite3, sys; print(sqlite3.connect(sys.argv[1]).execute("SELECT v FROM t").fetchone()[0])' "$ac_rootdb_dst/.silo-home/top.db" 2>&1)"

# Overlapping clones into one home: A fails after its in-progress record, B starts meanwhile; B must wait
# so A's rollback cannot restore stale provenance over B's credentials.
ac_cc="$ac_root/proj-cc"; ac_tree "$ac_cc"
ac_silo auth clone "$ac_proj1" "$ac_cc" --yes >/dev/null 2>&1
ac_cc_src="$ac_root/proj-cc-src"; mkdir -p "$ac_cc_src/.silo-home/.codex"; printf '{"k":"b"}' > "$ac_cc_src/.silo-home/.codex/auth.json"
mkdir -p "$ac_proj1/.silo-home/.config/zcc"; rm -f "$ac_root/cc.ready" "$ac_root/cc.go"
python3 - "$ac_proj1/.silo-home/.config/zcc/lock.db" "$ac_root/cc.ready" "$ac_root/cc.go" <<'PY' &
import os, sqlite3, sys, time
conn = sqlite3.connect(sys.argv[1], isolation_level=None)
conn.execute("CREATE TABLE IF NOT EXISTS t(v)")
conn.execute("BEGIN EXCLUSIVE")
open(sys.argv[2], "w").close()
# WHY: hold the lock until the test has checked clone B waiting, not for a guessed duration; bounded so a
# failed check cannot hang the suite.
deadline = time.monotonic() + 60
while not os.path.exists(sys.argv[3]) and time.monotonic() < deadline:
    time.sleep(0.05)
if os.path.exists(sys.argv[3]):
    # WHY: swapping the file under the waiting snapshot fails clone A's source-changed check after B has queued.
    open(sys.argv[1] + ".new", "w").close()
    os.replace(sys.argv[1] + ".new", sys.argv[1])
    conn.execute("COMMIT")
else:
    conn.execute("ROLLBACK")
    sys.exit(1)
PY
ac_cc_holder=$!
for _ in $(seq 100); do [ -e "$ac_root/cc.ready" ] && break; sleep 0.1; done
ac_silo auth clone "$ac_proj1" "$ac_cc" --yes --path .config/zcc/lock.db >"$ac_root/cc-a.out" 2>&1 &
ac_cc_a=$!
for _ in $(seq 50); do
  jq -e '.state == "in-progress" and (.files | index(".config/zcc/lock.db"))' "$ac_cc/.silo/auth-source.json" >/dev/null 2>&1 && break
  sleep 0.1
done
ac_cc_codex_before="$(ac_has "$ac_cc/.silo-home/.codex")"
ac_silo auth clone "$ac_cc_src" "$ac_cc" --yes >"$ac_root/cc-b.out" 2>&1 &
ac_cc_b=$!
ac_cc_b_seen=0
for _ in $(seq 100); do grep -q "waiting for another clone" "$ac_root/cc-b.out" 2>/dev/null && { ac_cc_b_seen=1; break; }; sleep 0.1; done
ac_cc_codex_waiting="$(ac_has "$ac_cc/.silo-home/.codex")"
ac_cc_a_alive="$(kill -0 "$ac_cc_a" 2>/dev/null && echo 1 || echo 0)"
# WHY: release the holder only once clone B is seen waiting with no destination subdirectory; otherwise the
# ordering under test was not reached, so stop every process instead of letting the clones race.
if [ "$ac_cc_b_seen" = 1 ] && [ "$ac_cc_codex_waiting" = 0 ]; then
  : > "$ac_root/cc.go"
else
  pkill -P "$ac_cc_b" 2>/dev/null; pkill -P "$ac_cc_a" 2>/dev/null
  kill "$ac_cc_b" "$ac_cc_a" "$ac_cc_holder" 2>/dev/null
fi
wait "$ac_cc_b"; ac_cc_b_rc=$?
wait "$ac_cc_a"; ac_cc_a_rc=$?
assert_eq       "auth clone overlapping: second clone seen waiting before the holder was released" "1" "$ac_cc_b_seen"
assert_eq       "auth clone overlapping: destination subdirectory absent before the clones" "0" "$ac_cc_codex_before"
assert_eq       "auth clone overlapping: first clone still holds the lock when checked" "1" "$ac_cc_a_alive"
assert_eq       "auth clone overlapping: waiting clone creates no destination subdirectory" "0" "$ac_cc_codex_waiting"
kill "$ac_cc_holder" 2>/dev/null; wait "$ac_cc_holder" 2>/dev/null
rm -rf "$ac_proj1/.silo-home/.config/zcc" "$ac_root/cc.ready" "$ac_root/cc.go"
assert_eq       "auth clone overlapping: failing clone exits 2" "2" "$ac_cc_a_rc"
assert_eq       "auth clone overlapping: second clone exits 0" "0" "$ac_cc_b_rc"
assert_contains "auth clone overlapping: second clone waited for the first" "$(cat "$ac_root/cc-b.out")" "waiting for another clone"
assert_eq       "auth clone overlapping: final provenance is the second clone's" "$ac_cc_src complete" "$(jq -r '.cloned_from + " " + .state' "$ac_cc/.silo/auth-source.json")"
assert_eq       "auth clone overlapping: second clone's credential kept" '{"k":"b"}' "$(cat "$ac_cc/.silo-home/.codex/auth.json" 2>/dev/null)"

# --- G1-R1: invalid [defaults].auth_paths type fails auth list instead of hiding all silos ---
ac_bad_cfg="$ac_root/bad-auth-paths.toml"
printf '[defaults]\nauth_paths = 5\n' > "$ac_bad_cfg"
ac_bad_cfg_out="$(HOME="$ac_host" XDG_STATE_HOME="$ac_host/.local/state" SILOAI_CONFIG="$ac_bad_cfg" SILOAI_AUTH_SCAN_ROOTS="$ac_root" "$REPO/silo" auth list 2>&1)"; ac_bad_cfg_rc=$?
assert_eq       "auth list bad auth_paths type: exit 2" "2" "$ac_bad_cfg_rc"
assert_contains "auth list bad auth_paths type: error message" "$ac_bad_cfg_out" "auth_paths must be a list"

# --- G1-R2: unknown SILOAI_HOME_AGENT rejected just like run.sh ---
ac_bad_ha_out="$(SILOAI_HOME_AGENT=claud ac_silo auth clone "$ac_proj1" "$ac_cc" --yes 2>&1)"; ac_bad_ha_rc=$?
assert_eq       "auth clone unknown SILOAI_HOME_AGENT: exit 2" "2" "$ac_bad_ha_rc"
assert_contains "auth clone unknown SILOAI_HOME_AGENT: error message" "$ac_bad_ha_out" "SILOAI_HOME_AGENT must name an agent"

ac_idle="$ac_root/proj-idle"; ac_tree "$ac_idle"; mkdir -p "$ac_idle/.silo-home/.config/myagent"
chmod 700 "$ac_idle/.silo-home" "$ac_idle/.silo-home/.config" "$ac_idle/.silo-home/.config/myagent"
ac_idle_db="$ac_idle/.silo-home/.config/myagent/tokens.db"
python3 -c 'import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute("CREATE TABLE t(k, v)"); c.execute("INSERT INTO t VALUES (?, ?)", ("tok", "idle-old")); c.commit(); c.close()' "$ac_idle_db"
rm -f "$ac_root/idle.ready"
python3 - "$ac_idle_db" "$ac_root/idle.ready" <<'PY2' &
import sqlite3, sys, time
conn = sqlite3.connect(sys.argv[1])
conn.execute("SELECT count(*) FROM t").fetchall()
open(sys.argv[2], "w").close()
time.sleep(30)
PY2
ac_idle_pid=$!
for _ in $(seq 100); do [ -e "$ac_root/idle.ready" ] && break; sleep 0.1; done
ac_idle_before="$(sha256sum "$ac_idle_db")"
out="$(ac_silo auth clone "$ac_proj1" "$ac_idle" --yes --path .config/myagent/tokens.db 2>&1)"; rc=$?
kill "$ac_idle_pid" 2>/dev/null; wait "$ac_idle_pid" 2>/dev/null
assert_eq       "auth clone sqlite target open idle (rollback journal): exit 2" "2" "$rc"
assert_contains "auth clone sqlite target open idle (rollback journal): explains" "$out" "is open in another process"
assert_eq       "auth clone sqlite target open idle (rollback journal): db untouched" "$ac_idle_before" "$(sha256sum "$ac_idle_db")"

ac_fd_src="$ac_root/proj-fdsrc"; mkdir -p "$ac_fd_src/.silo-home/.cfg"
python3 -c 'import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute("CREATE TABLE t(v)"); c.execute("INSERT INTO t VALUES (?)", ("roll-db",)); c.commit(); c.close()' "$ac_fd_src/.silo-home/.cfg/roll.db"
python3 -c 'import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute("PRAGMA journal_mode=WAL"); c.execute("CREATE TABLE t(v)"); c.execute("INSERT INTO t VALUES (?)", ("wal-db",)); c.commit(); c.close()' "$ac_fd_src/.silo-home/.cfg/walmode.db"
ac_fd_dst="$ac_root/proj-fddst"; ac_tree "$ac_fd_dst"
out="$(ac_silo auth clone "$ac_fd_src/.silo-home" "$ac_fd_dst" --yes --path .cfg/roll.db --path .cfg/walmode.db 2>&1)"; rc=$?
assert_eq "auth clone SQLite without a WAL: succeeds" "0" "$rc"
assert_eq "auth clone journal database: content kept" "roll-db" "$(sqlite3 "$ac_fd_dst/.silo-home/.cfg/roll.db" 'SELECT v FROM t')"
assert_eq "auth clone WAL-mode database: content kept" "wal-db" "$(sqlite3 "$ac_fd_dst/.silo-home/.cfg/walmode.db" 'SELECT v FROM t')"


ac_n3_cfg="$ac_root/n3.toml"; mkdir -p "$ac_adhoc/n3"
printf '[agent."claude"]\ndata_identity = "quoted"\ndata_profile = "legacy"\n[defaults]\ndata_identity = "plain"\n' > "$ac_n3_cfg"
ac_n3_home="$("$REPO/dist/silo-core" data_policy --home "$ac_host" --project "$ac_adhoc/n3" --agent claude \
  --identity plain --state-root "$ac_host/.local/state/siloai/scopes" | jq -r .state_home)"
ac_n3_label="scoped:$(basename "$(dirname "$ac_n3_home")" | cut -c1-12)"
out="$(env -u SILOAI_DATA_PROFILE HOME="$ac_host" XDG_STATE_HOME="$ac_host/.local/state" SILOAI_CONFIG="$ac_n3_cfg" \
  SILOAI_AUTH_SCAN_ROOTS="$ac_root" "$REPO/silo" auth clone "$ac_proj1" "$ac_adhoc/n3" --agent claude --dry-run 2>&1)"; rc=$?
assert_eq       "auth clone [agent.\"claude\"] ignored like the launcher: data_profile falls back to scoped" "0" "$rc"
assert_contains "auth clone [agent.\"claude\"] ignored like the launcher: [defaults] data_identity used" "$out" "-> $ac_n3_label"

ac_n2_home="$("$REPO/dist/silo-core" data_policy --home "$ac_host" --project "$ac_proj1" --agent claude \
  --identity default --state-root "$ac_host/.local/state/siloai/scopes" | jq -r .state_home)"
mkdir -p "$ac_n2_home/.claude" "$(dirname "$ac_n2_home")/config"
printf '{"token":"scoped-src"}' > "$ac_n2_home/.claude/.credentials.json"
ac_n2_label="scoped:$(basename "$(dirname "$ac_n2_home")" | cut -c1-12)"
mkdir -p "$ac_adhoc/n2"
out="$(env -u SILOAI_CONFIG HOME="$ac_host" XDG_STATE_HOME="$ac_host/.local/state" SILOAI_DATA_PROFILE=scoped \
  SILOAI_AUTH_SCAN_ROOTS="$ac_root" "$REPO/silo" auth clone "$ac_proj1" "$ac_adhoc/n2" --agent claude --dry-run 2>&1)"; rc=$?
assert_eq       "auth clone SILOAI_DATA_PROFILE=scoped project source: exit 0" "0" "$rc"
assert_contains "auth clone SILOAI_DATA_PROFILE=scoped project source: scoped home is the source" "$out" "from $ac_n2_label ->"
out="$(env -u SILOAI_CONFIG HOME="$ac_host" XDG_STATE_HOME="$ac_host/.local/state" SILOAI_DATA_PROFILE=scoped \
  SILOAI_AUTH_SCAN_ROOTS="$ac_root" "$REPO/silo" auth clone "$ac_proj1/.silo-home" "$ac_adhoc/n2" --agent claude --dry-run 2>&1)"
assert_contains "auth clone SILOAI_DATA_PROFILE=scoped explicit .silo-home source: still that home" "$out" "from $ac_proj1 ->"
rm -rf "$(dirname "$ac_n2_home")"
ac_n2b_home="$("$REPO/dist/silo-core" data_policy --home "$ac_host" --project "$ac_rootdb" --agent claude \
  --identity default --state-root "$ac_host/.local/state/siloai/scopes" | jq -r .state_home)"
mkdir -p "$ac_n2b_home/.claude" "$(dirname "$ac_n2b_home")/config"
printf '{"token":"scoped-bare"}' > "$ac_n2b_home/.claude/.credentials.json"
ac_n2b_label="scoped:$(basename "$(dirname "$ac_n2b_home")" | cut -c1-12)"
out="$(env -u SILOAI_CONFIG HOME="$ac_host" XDG_STATE_HOME="$ac_host/.local/state" SILOAI_DATA_PROFILE=scoped \
  SILOAI_AUTH_SCAN_ROOTS="$ac_root" "$REPO/silo" auth clone "$ac_rootdb" "$ac_adhoc/n2" --agent claude --dry-run 2>&1)"; rc=$?
assert_eq       "auth clone SILOAI_DATA_PROFILE=scoped bare .silo-home dir source: exit 0" "0" "$rc"
assert_contains "auth clone SILOAI_DATA_PROFILE=scoped bare .silo-home dir source: scoped home is the source" "$out" "from $ac_n2b_label ->"
out="$(env -u SILOAI_CONFIG -u SILOAI_DATA_PROFILE HOME="$ac_host" XDG_STATE_HOME="$ac_host/.local/state" \
  SILOAI_AUTH_SCAN_ROOTS="$ac_root" "$REPO/silo" auth clone "$ac_rootdb" "$ac_adhoc/n2" --agent claude --dry-run --path top.db 2>&1)"
assert_contains "auth clone bare .silo-home dir source without SILOAI_DATA_PROFILE: listed tree still the source" "$out" "from $ac_rootdb ->"
rm -rf "$(dirname "$ac_n2b_home")"

# WHY: a fake host home holding a Stow-like config.toml link, a private directory and a Git repo directly in it.
ac_wh="$ac_root/wg-home"
(umask 077; mkdir -p "$ac_wh/.local/state" "$ac_wh/.ssh" "$ac_wh/.config/siloai" "$ac_wh/dot/bai" \
  "$ac_wh/Projekty/p" "$ac_wh/repo/sub")
printf '[defaults]\n' > "$ac_wh/dot/bai/config.toml"; chmod 600 "$ac_wh/dot/bai/config.toml"
ln -s "$ac_wh/dot/bai/config.toml" "$ac_wh/.config/siloai/config.toml"
git -C "$ac_wh/repo" init -q
ac_wg=( "${ac_zc[@]}" HOME="$ac_wh" XDG_STATE_HOME="$ac_wh/.local/state" SILOAI_CONFIG="$ac_wh/.config/siloai/config.toml" )

out="$(ac_pty "$ac_wh" --eof -- "${ac_wg[@]}" "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "workspace guard (pty) \$HOME: exit 2" "2" "$rc"
assert_absent   "workspace guard (pty) \$HOME: no [i/r/n] prompt" "$out" "Choice [i/r/n]"
assert_contains "workspace guard (pty) \$HOME: host-home reason first" "$out" "workspace $ac_wh contains the host home $ac_wh"
assert_absent   "workspace guard (pty) \$HOME: not the config reason" "$out" "siloai config"
assert_contains "workspace guard (pty) \$HOME: remediation" "$out" "or use: silo x <agent>"
assert_eq       "workspace guard (pty) \$HOME: no .nosilo" "0" "$(ac_has "$ac_wh/.nosilo")"
out="$(ac_pty "$ac_wh/.ssh" --eof -- "${ac_wg[@]}" "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "workspace guard (pty) ~/.ssh: exit 2" "2" "$rc"
assert_contains "workspace guard (pty) ~/.ssh: private directory" "$out" "inside the private host directory $ac_wh/.ssh"
assert_eq       "workspace guard (pty) ~/.ssh: no .nosilo" "0" "$(ac_has "$ac_wh/.ssh/.nosilo")"
out="$(ac_pty "$ac_wh/dot" --eof -- "${ac_wg[@]}" "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "workspace guard (pty) config repo: exit 2" "2" "$rc"
assert_contains "workspace guard (pty) config repo: names the resolved config" "$out" "contains the siloai config $ac_wh/dot/bai/config.toml"
assert_contains "workspace guard (pty) config repo: names the link" "$out" "resolved from $ac_wh/.config/siloai/config.toml"
assert_eq       "workspace guard (pty) config repo: no .nosilo" "0" "$(ac_has "$ac_wh/dot/.nosilo")"
out="$(ac_pty "$ac_wh/Projekty/p" --eof -- "${ac_wg[@]}" "$REPO/silo" c -- --version)"
assert_contains "workspace guard (pty) project dir: still prompts" "$out" "Choice [i/r/n]"
out="$(ac_pty "$ac_wh" --eof -- "${ac_wg[@]}" "$REPO/silo" x c -- --version)"; rc=$?
assert_absent   "silo x in \$HOME: no prompt" "$out" "no .silo/silo.yaml found"
assert_eq       "silo x in \$HOME: exit 0" "0" "$rc"
assert_contains "silo x in \$HOME: launches" "$out" "FAKE_PODMAN run"
assert_eq       "silo x in \$HOME: no .nosilo" "0" "$(ac_has "$ac_wh/.nosilo")"
out="$(cd "$ac_wh" && "${ac_wg[@]}" SILOAI_DRYRUN=1 "$REPO/silo" c -- --version </dev/null 2>&1)"; rc=$?
assert_eq       "scoped dry run in \$HOME: exit 2" "2" "$rc"
assert_contains "scoped dry run in \$HOME: reason" "$out" "contains the host home"
out="$(cd "$ac_wh/Projekty/p" && "${ac_wg[@]}" SILOAI_DRYRUN=1 "$REPO/silo" c -- --version </dev/null 2>&1)"; rc=$?
assert_eq       "scoped dry run in a project: exit 0" "0" "$rc"
assert_absent   "scoped dry run in a project: nothing is run" "$out" "FAKE_PODMAN run"
out="$(cd "$ac_wh" && "${ac_wg[@]}" SILOAI_DATA_PROFILE=legacy "$REPO/silo" c -- --version </dev/null 2>&1)"; rc=$?
assert_eq       "legacy in \$HOME: exit 2" "2" "$rc"
assert_contains "legacy in \$HOME: reason" "$out" "contains the host home"
assert_absent   "legacy in \$HOME: nothing is run" "$out" "FAKE_PODMAN run"
out="$(ac_pty "$ac_wh/.ssh" --eof -- "${ac_wg[@]}" SILOAI_DATA_PROFILE=legacy "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "legacy (pty) ~/.ssh: exit 2" "2" "$rc"
assert_absent   "legacy (pty) ~/.ssh: no prompt" "$out" "Choice [i/r/n]"
assert_eq       "legacy (pty) ~/.ssh: no .nosilo" "0" "$(ac_has "$ac_wh/.ssh/.nosilo")"
out="$("${ac_wg[@]}" SILOAI_AUTH_SCAN_ROOTS="$ac_root" "$REPO/silo" auth clone "$ac_proj1" "scoped:$ac_wh/dot:claude" --yes 2>&1)"; rc=$?
assert_eq       "auth clone into the config repo scope: exit 2" "2" "$rc"
assert_contains "auth clone into the config repo scope: reason" "$out" "contains the siloai config"
out="$(ac_pty "$ac_wh/repo/sub" --expect 'Choice [i/r/n]' --send i -- "${ac_wg[@]}" "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "init (pty) repo in \$HOME: exit 2" "2" "$rc"
assert_contains "init (pty) repo in \$HOME: explains the Git rule" "$out" "$ac_wh/repo is a Git repo directly in your home"
assert_contains "init (pty) repo in \$HOME: remediation" "$out" "subdirectory such as ~/Projekty"
assert_eq       "init (pty) repo in \$HOME: nothing created" "0" "$(ac_has "$ac_wh/.silo")"
ac_gh="$ac_root/gh/home"; (umask 077; mkdir -p "$ac_gh/.local/state" "$ac_gh/w"); git -C "$ac_gh" init -q
out="$(ac_pty "$ac_gh/w" --expect 'Choice [i/r/n]' --send i -- "${ac_zc[@]}" HOME="$ac_gh" XDG_STATE_HOME="$ac_gh/.local/state" \
  "$REPO/silo" c -- --version)"; rc=$?
assert_eq       "init (pty) Git \$HOME: exit 2" "2" "$rc"
assert_absent   "init (pty) Git \$HOME: never asks to initialize an ancestor" "$out" "Initialize $ac_root/gh?"
assert_contains "init (pty) Git \$HOME: explains" "$out" "your home directory is inside the Git repo $ac_gh"
assert_eq       "init (pty) Git \$HOME: nothing created" "0" "$(ac_has "$ac_root/gh/.silo")"
mkdir -p "$ac_wh/.config/foo"
out="$(cd "$ac_wh" && "${ac_wg[@]}" "$REPO/silo" init "$ac_wh/.config/foo" </dev/null 2>&1)"; rc=$?
assert_eq       "silo init ~/.config/foo: exit 2" "2" "$rc"
assert_contains "silo init ~/.config/foo: reason" "$out" "inside the private host directory $ac_wh/.config"
assert_eq       "silo init ~/.config/foo: nothing created" "0" "$(ac_has "$ac_wh/.config/foo/.silo")"

ac_rf="$ac_root/rf"; ac_rf_host="$ac_rf/host"; ac_rf_bin="$ac_rf/bin"
mkdir -p "$ac_rf_bin"
cat > "$ac_rf_bin/podman" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  ps) printf '%s' "${FAKE_IDS:-}" ;;
  inspect) printf '%s' "${FAKE_INSPECT:-}" ;;
esac
exit "${FAKE_RC:-0}"
EOF
chmod +x "$ac_rf_bin/podman"
ac_rfs() {
  env -u SILOAI_IMAGE -u SILOAI_LAYER -u SILOAI_DATA_PROFILE -u SILOAI_CONFIG \
    HOME="$ac_rf_host" XDG_STATE_HOME="$ac_rf_host/.local/state" SILOAI_RUNTIME=podman \
    PATH="$ac_rf_bin:$PATH" "$REPO/silo" "$@"
}
ac_rf_manifest() { (cd "$1" && { find . -type f -exec sha256sum {} +; find . -printf '%p %m %y\n'; } | sort); }
ac_rf_changed() {
  diff <(printf '%s\n' "$1") <(printf '%s\n' "$2") | sed -n 's/^[<>] [0-9a-f]\{64\}  //p;s/^[<>] \(\.[^ ]*\) [0-9]* [fdl]$/\1/p' \
    | sed 's/\.bak-[0-9TZ-]*$/.bak-STAMP/' | LC_ALL=C sort -u | tr '\n' ' '
}
ac_rf_reset() {
  rm -rf "$ac_rf_host" "$ac_rf/proj"
  mkdir -p "$ac_rf_host/.claude" "$ac_rf_host/.codex" "$ac_rf_host/.local/state" "$ac_rf/proj/.silo-home/.claude" "$ac_rf/proj/.silo-home/.codex"
  printf '{"claudeAiOauth":{"accessToken":"HOSTACCESS-209","refreshToken":"HOSTREFRESH-209","expiresAt":4102444800000}}' > "$ac_rf_host/.claude/.credentials.json"
  printf '{"oauthAccount":{"emailAddress":"user@example.test"},"projects":{"/x":{}}}' > "$ac_rf_host/.claude.json"
  printf '{"tokens":{"refresh_token":"HOSTCODEX-209"},"last_refresh":"2026-12-25T10:00:00Z"}' > "$ac_rf_host/.codex/auth.json"
  printf '{"claudeAiOauth":{"accessToken":"OLDACCESS-209","expiresAt":0}}' > "$ac_rf/proj/.silo-home/.claude/.credentials.json"
  printf '{\n  "projects": {}\n}\n' > "$ac_rf/proj/.silo-home/.claude.json"
  printf '{"tokens":{"refresh_token":"OLDCODEX-209"},"last_refresh":"2026-12-02T10:00:00Z"}' > "$ac_rf/proj/.silo-home/.codex/auth.json"
  printf 'unrelated\n' > "$ac_rf/proj/.silo-home/.unrelated"
  ac_tree "$ac_rf/proj"
  chmod 700 "$ac_rf_host" "$ac_rf_host/.claude" "$ac_rf_host/.codex" "$ac_rf/proj/.silo-home" "$ac_rf/proj/.silo-home/.claude" "$ac_rf/proj/.silo-home/.codex"
  chmod 600 "$ac_rf_host/.claude.json" "$ac_rf_host"/.claude/.credentials.json "$ac_rf_host"/.codex/auth.json "$ac_rf/proj/.silo-home/.claude/.credentials.json" \
    "$ac_rf/proj/.silo-home/.codex/auth.json" "$ac_rf/proj/.silo-home/.claude.json"
}
ac_rf_secrets='HOSTACCESS-209 HOSTREFRESH-209 HOSTCODEX-209 OLDACCESS-209 OLDCODEX-209'
ac_rf_leak() { local t; for t in $ac_rf_secrets; do case "$1" in *"$t"*) echo "leaked $t"; return;; esac; done; echo none; }

ac_rf_reset
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --dry-run 2>&1)"; rc=$?
assert_eq       "auth refresh --dry-run: exit 0" "0" "$rc"
assert_contains "auth refresh --dry-run: claude staleness from expiresAt 0" "$out" "claude: target expired (expiresAt 0); host valid until 2100-01-01T00:00:00Z"
assert_contains "auth refresh --dry-run: codex staleness from last_refresh" "$out" "codex: target last_refresh 2026-12-02T10:00:00Z; host last_refresh 2026-12-25T10:00:00Z"
assert_contains "auth refresh --dry-run: plans the claude login" "$out" "claude .claude/.credentials.json: replace (host is newer; backup kept)"
assert_contains "auth refresh --dry-run: plans the oauthAccount merge" "$out" "claude .claude.json: merge oauthAccount only (backup kept)"
assert_contains "auth refresh --dry-run: plans the codex login" "$out" "codex .codex/auth.json: replace (host is newer; backup kept)"
for ac_rf_agent in pi gh agy llm vibe; do
  assert_contains "auth refresh: $ac_rf_agent is reported, not copied" "$out" "  $ac_rf_agent: "
done
assert_contains "auth refresh: gh reason and login command" "$out" "gh: the host login lives in the system keyring, not in a file; log in inside the silo: silo s, then gh auth login"
assert_contains "auth refresh: rotation warning" "$out" "the first side to refresh"
assert_contains "auth refresh --dry-run: says nothing written" "$out" "dry run: nothing written"
assert_eq       "auth refresh --dry-run: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"
assert_eq       "auth refresh --dry-run: no token text in output" "none" "$(ac_rf_leak "$out")"

out="$(ac_rfs auth refresh "$ac_rf/proj" 2>&1 </dev/null)"; rc=$?
assert_eq       "auth refresh non-TTY without --yes: exit 2" "2" "$rc"
assert_contains "auth refresh non-TTY without --yes: refuses" "$out" "without --yes"
assert_eq       "auth refresh non-TTY without --yes: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"

out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
after="$(ac_rf_manifest "$ac_rf/proj")"
assert_eq       "auth refresh --yes: exit 0" "0" "$rc"
assert_eq       "auth refresh --yes: no token text in output" "none" "$(ac_rf_leak "$out")"
assert_eq       "auth refresh --yes: claude login is the host file" "$(cat "$ac_rf_host/.claude/.credentials.json")" "$(cat "$ac_rf/proj/.silo-home/.claude/.credentials.json")"
assert_eq       "auth refresh --yes: codex login is the host file" "$(cat "$ac_rf_host/.codex/auth.json")" "$(cat "$ac_rf/proj/.silo-home/.codex/auth.json")"
assert_eq       "auth refresh --yes: logins are 0600" "600 600" "$(stat -c %a "$ac_rf/proj/.silo-home/.claude/.credentials.json" "$ac_rf/proj/.silo-home/.codex/auth.json" | tr '\n' ' ' | sed 's/ $//')"
assert_eq       "auth refresh --yes: .claude.json keeps its content and gains only oauthAccount" \
  "$(printf '{\n  "projects": {},\n  "oauthAccount": {"emailAddress":"user@example.test"}\n}\n')" "$(cat "$ac_rf/proj/.silo-home/.claude.json")"
assert_eq       "auth refresh --yes: only the allowed files, their backups and provenance changed" \
  "./.silo-home/.claude.json ./.silo-home/.claude.json.bak-STAMP ./.silo-home/.claude/.credentials.json ./.silo-home/.claude/.credentials.json.bak-STAMP ./.silo-home/.codex/auth.json ./.silo-home/.codex/auth.json.bak-STAMP ./.silo/auth-source.json " \
  "$(ac_rf_changed "$before" "$after")"
assert_eq       "auth refresh --yes: backup keeps the old claude login" "1" "$(grep -l OLDACCESS-209 "$ac_rf"/proj/.silo-home/.claude/.credentials.json.bak-* 2>/dev/null | wc -l | tr -d ' ')"
assert_eq       "auth refresh --yes: backup keeps the old codex login" "1" "$(grep -l OLDCODEX-209 "$ac_rf"/proj/.silo-home/.codex/auth.json.bak-* 2>/dev/null | wc -l | tr -d ' ')"
assert_eq       "auth refresh --yes: the unrelated file is untouched" "unrelated" "$(cat "$ac_rf/proj/.silo-home/.unrelated")"
assert_contains "auth refresh --yes: provenance mode" "$(cat "$ac_rf/proj/.silo/auth-source.json")" '"mode": "host-refresh"'
assert_contains "auth refresh --yes: provenance complete" "$(cat "$ac_rf/proj/.silo/auth-source.json")" '"state": "complete"'
assert_contains "auth status reports the refresh" "$(ac_rfs auth status "$ac_rf/proj" 2>&1)" "refreshed from the host home at"
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh again: exit 0" "0" "$rc"
assert_contains "auth refresh again: identical files are skipped" "$out" "skip (identical to host)"
assert_contains "auth refresh again: nothing to do" "$out" "nothing to refresh"

ac_rf_reset
printf '{"last_refresh":"2026-12-26T10:00:00Z"}' > "$ac_rf/proj/.silo-home/.codex/auth.json"
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --agent codex --yes 2>&1)"; rc=$?
assert_eq       "auth refresh fresh codex: exit 0" "0" "$rc"
assert_contains "auth refresh fresh codex: target kept" "$out" "codex .codex/auth.json: skip (target is not older than host (--force replaces it))"
assert_eq       "auth refresh fresh codex: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"

ac_rf_reset
rm -f "$ac_rf_host/.codex/auth.json"
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh missing host codex file: exit 0" "0" "$rc"
assert_contains "auth refresh missing host codex file: skipped" "$out" "codex .codex/auth.json: skip (no host file)"
assert_contains "auth refresh missing host codex file: claude refreshed" "$out" "refreshed 2 file(s)"
assert_contains "auth refresh missing host codex file: target codex kept" "$(cat "$ac_rf/proj/.silo-home/.codex/auth.json")" "OLDCODEX-209"

ac_rf_reset
: > "$ac_rf_host/.codex/auth.json"
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh empty host file: exit 2" "2" "$rc"
assert_contains "auth refresh empty host file: refused" "$out" "host file ~/.codex/auth.json is empty"
assert_eq       "auth refresh empty host file: nothing written, claude too" "$before" "$(ac_rf_manifest "$ac_rf/proj")"
printf '{ not json' > "$ac_rf_host/.codex/auth.json"
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh invalid host file: exit 2" "2" "$rc"
assert_contains "auth refresh invalid host file: refused" "$out" "is not a non-empty JSON object"

ac_rf_reset
rm -f "$ac_rf_host/.codex/auth.json"; printf '{"a":1}' > "$ac_rf_host/real.json"; ln -s "$ac_rf_host/real.json" "$ac_rf_host/.codex/auth.json"
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh symlinked host file: exit 2" "2" "$rc"
assert_contains "auth refresh symlinked host file: refused" "$out" "host file ~/.codex/auth.json cannot be used"
assert_eq       "auth refresh symlinked host file: nothing written" "$before" "$(ac_rf_manifest "$ac_rf/proj")"

ac_rf_id=0123456789abcdef0123
ac_rf_reset
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(FAKE_IDS="$ac_rf_id" FAKE_INSPECT="$(printf '%s\t/unrelated\t%s\n' "$ac_rf_id" "$ac_rf/proj/.silo-home/.claude")" ac_rfs auth refresh "$ac_rf/proj" 2>&1 </dev/null)"; rc=$?
assert_eq       "auth refresh with a container mounting the home: exit 2" "2" "$rc"
assert_contains "auth refresh with a container mounting the home: refused" "$out" "a session is running (container 0123456789ab)"
assert_eq       "auth refresh with a container mounting the home: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"
out="$(FAKE_IDS="$ac_rf_id" FAKE_INSPECT="$(printf '%s\t%s\n' "$ac_rf_id" "$ac_rf/proj/.silo-home")" ac_rfs auth refresh "$ac_rf/proj" --dry-run 2>&1)"; rc=$?
assert_eq       "auth refresh --dry-run with a running container: exit 0" "0" "$rc"
assert_contains "auth refresh --dry-run with a running container: notes it" "$out" "running session: container 0123456789ab uses this home"
assert_contains "auth refresh --dry-run with a running container: needs --yes" "$out" "a real run needs --yes while a session of the silo is running or cannot be ruled out"
out="$(FAKE_IDS="$ac_rf_id" FAKE_INSPECT="$(printf '%s\t%s\n' "$ac_rf_id" "$ac_rf/proj/.silo-home")" ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh --yes with a running container: exit 0" "0" "$rc"
assert_contains "auth refresh --yes with a running container: refreshed" "$out" "refreshed 3 file(s)"
ac_rf_reset
out="$(FAKE_IDS="$ac_rf_id" FAKE_INSPECT="$(printf '%s\t%s\n' "$ac_rf_id" "$ac_rf/other/.silo-home")" ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh with a container of another home: exit 0" "0" "$rc"
assert_absent   "auth refresh with a container of another home: no session reported" "$out" "running session"
ac_rf_reset
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(FAKE_RC=1 ac_rfs auth refresh "$ac_rf/proj" 2>&1 </dev/null)"; rc=$?
assert_eq       "auth refresh with an unreachable runtime: exit 2 (fails closed)" "2" "$rc"
assert_contains "auth refresh with an unreachable runtime: says why" "$out" "cannot tell whether a session is running"
assert_eq       "auth refresh with an unreachable runtime: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"
out="$(FAKE_RC=1 ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh --yes with an unreachable runtime: exit 0" "0" "$rc"
# WHY: a virtiofsd-named process whose command line names the home stands for a persistent VM
ac_rf_reset
before="$(ac_rf_manifest "$ac_rf/proj")"
(exec -a virtiofsd python3 -c 'import time; time.sleep(60)' --shared-dir "$ac_rf/proj/.silo-home") & ac_rf_vm=$!
sleep 0.5
out="$(ac_rfs auth refresh "$ac_rf/proj" 2>&1 </dev/null)"; rc=$?
kill "$ac_rf_vm" 2>/dev/null; wait "$ac_rf_vm" 2>/dev/null
assert_eq       "auth refresh with a VM process on the home: exit 2" "2" "$rc"
assert_contains "auth refresh with a VM process on the home: refused" "$out" "a session is running (process "
assert_eq       "auth refresh with a VM process on the home: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"

ac_rf_reset
printf '{"last_refresh":"2026-12-26T10:00:00Z","tokens":{"refresh_token":"OLDCODEX-209"}}' > "$ac_rf/proj/.silo-home/.codex/auth.json"
out="$(ac_rfs auth refresh "$ac_rf/proj" --agent codex --yes --force 2>&1)"; rc=$?
assert_eq       "auth refresh --force: replaces a newer-dated silo login" "0" "$rc"
assert_eq       "auth refresh --force: codex login is the host file" "$(cat "$ac_rf_host/.codex/auth.json")" "$(cat "$ac_rf/proj/.silo-home/.codex/auth.json")"
assert_eq       "auth refresh --force: still no token text in output" "none" "$(ac_rf_leak "$out")"
ac_rf_reset
printf '{"OPENAI_API_KEY":"HOSTCODEX-209"}' > "$ac_rf_host/.codex/auth.json"; chmod 600 "$ac_rf_host/.codex/auth.json"
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --agent codex --yes 2>&1)"; rc=$?
assert_contains "auth refresh undated host file: dated target kept" "$out" "host file has no usable date; the dated target is kept"
assert_eq       "auth refresh undated host file: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"
ac_rf_reset
printf '{"claudeAiOauth":{"accessToken":"HOSTACCESS-209","expiresAt":0}}' > "$ac_rf_host/.claude/.credentials.json"
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh host claude expiresAt 0: exit 2" "2" "$rc"
assert_contains "auth refresh host claude expiresAt 0: refused" "$out" "has expiresAt 0 (logged out)"
assert_eq       "auth refresh host claude expiresAt 0: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes --force --agent claude 2>&1)"; rc=$?
assert_eq       "auth refresh host claude expiresAt 0 --force: exit 0" "0" "$rc"
ac_rf_reset
printf '{"claudeAiOauth":{"accessToken":"NEWER-209","expiresAt":4202444800000}}' > "$ac_rf/proj/.silo-home/.claude/.credentials.json"
out="$(ac_rfs auth refresh "$ac_rf/proj" --agent claude --yes 2>&1)"; rc=$?
assert_contains "auth refresh kept claude login: no oauthAccount merge" "$out" "claude .claude.json: skip (claude login not refreshed)"
assert_eq       "auth refresh kept claude login: .claude.json untouched" "$(printf '{\n  "projects": {}\n}\n')" "$(cat "$ac_rf/proj/.silo-home/.claude.json")"

ac_rf_reset
rm -f "$ac_rf/proj/.silo-home/.codex/auth.json"; ln -s "$ac_rf_host/real.json" "$ac_rf/proj/.silo-home/.codex/auth.json"
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh symlinked target file: exit 2" "2" "$rc"
assert_contains "auth refresh symlinked target file: refused" "$out" "refusing to replace it"
assert_eq       "auth refresh symlinked target file: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"
ac_rf_reset
ln "$ac_rf/proj/.silo-home/.codex/auth.json" "$ac_rf/hardlink"
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh hard-linked target file: exit 2" "2" "$rc"
rm -f "$ac_rf/hardlink"
ac_rf_reset
rm -f "$ac_rf/proj/.silo-home/.codex/auth.json"; mkfifo "$ac_rf/proj/.silo-home/.codex/auth.json"
out="$(timeout 20 env HOME="$ac_rf_host" XDG_STATE_HOME="$ac_rf_host/.local/state" SILOAI_RUNTIME=podman PATH="$ac_rf_bin:$PATH" "$REPO/silo" auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh FIFO target file: exit 2 without blocking" "2" "$rc"
ac_rf_reset
(cd "$ac_rf/proj/.silo-home/.codex" && chmod 0644 auth.json)
out="$(ac_rfs auth refresh "$ac_rf/proj" --yes 2>&1)"; rc=$?
assert_eq       "auth refresh with a 0644 target login: exit 0" "0" "$rc"
assert_eq       "auth refresh backup is a private regular copy" "600 1" "$(stat -c '%a %h' "$ac_rf"/proj/.silo-home/.codex/auth.json.bak-* | tr '\n' ' ' | sed 's/ $//')"
assert_eq       "auth refresh backup is not the live inode" "1" "$([ "$(stat -c %i "$ac_rf"/proj/.silo-home/.codex/auth.json.bak-*)" != "$(stat -c %i "$ac_rf/proj/.silo-home/.codex/auth.json")" ] && echo 1 || echo 0)"
ac_rf_reset
ac_rf_reset
before="$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --agent pi --agent gh 2>&1)"; rc=$?
assert_eq       "auth refresh --agent pi --agent gh: exit 2, nothing to refresh" "2" "$rc"
assert_contains "auth refresh --agent pi --agent gh: reports pi" "$out" "pi: provider logins are never copied by refresh; log in inside the silo: silo pi, then /login"
assert_absent   "auth refresh --agent pi --agent gh: no vibe line" "$out" "  vibe: "
assert_contains "auth refresh --agent pi --agent gh: says why it stops" "$out" "nothing to refresh: --agent names only logins that cannot be refreshed"
assert_eq       "auth refresh --agent pi --agent gh: writes nothing" "$before" "$(ac_rf_manifest "$ac_rf/proj")"
out="$(ac_rfs auth refresh "$ac_rf/proj" --agent nonesuch 2>&1)"; rc=$?
assert_eq       "auth refresh --agent nonesuch: exit 2" "2" "$rc"

ac_rf_reset
out="$(ac_rfs auth refresh "$ac_rf/proj" --dry-run 2>&1)"
out_py="$(env -u SILOAI_IMAGE -u SILOAI_LAYER -u SILOAI_DATA_PROFILE -u SILOAI_CONFIG HOME="$ac_rf_host" XDG_STATE_HOME="$ac_rf_host/.local/state" \
  PATH="$ac_rf_bin:$PATH" SILOAI_RUNTIME=podman "$REPO/dist/silo-core" auth_clone refresh "$ac_rf/proj" --dry-run 2>&1)"
assert_eq       "auth refresh: launcher and direct silo-core print the same plan" "$out_py" "$out"

ac_n9="$(bash -c '. "$1"; T_PASS=41; T_FAIL=0; T_SKIP=0
  eval "$(sed -n "1,/^fi\$/p" "$2")"; eval "$(tail -n 1 "$2")"
  printf "counters=%s standalone=%s" "$T_PASS" "${ac_standalone-unset}"' "$T_HERE/test.sh" "$T_HERE/lib.sh" "$T_HERE/51-auth-clone-and-zeroconfig.sh" 2>&1)"
assert_eq       "51 sourced with lib.sh loaded: counters kept, no summary" "counters=41 standalone=0" "$ac_n9"

rm -rf "$ac_root"
if [ "$ac_standalone" = 1 ]; then t_summary; fi
