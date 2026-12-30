#!/usr/bin/env bash
# 61-secrets.sh — data_env_file and data_keyring (ticket-215): 0600 file checks, fake secret-tool, precedence,
# variant and isolated withholding, no value on argv or in a dry run.
# Standalone: bash test/61-secrets.sh   (also sourced by test.sh quick)

# shellcheck disable=SC2031,SC2016
sx_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  sx_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

sx_root="$(mktemp -d)"; T_TMP+=("$sx_root"); sx_root="$(cd "$sx_root" && pwd -P)"
sx_home="$sx_root/home"; sx_bin="$sx_root/bin"; sx_work="$sx_root/work"; sx_log="$sx_root/log"
mkdir -p "$sx_home/.config/siloai" "$sx_bin" "$sx_work" "$sx_log"
sx_file="$sx_home/.config/siloai/secrets.env"
printf '%s\n' '# tokens' 'FILE_TOKEN=file-secret-AAA' 'BOTH_TOKEN="both-from-file-BBB"' > "$sx_file"; chmod 600 "$sx_file"
# shellcheck disable=SC2016  # the stub bodies expand in the stub, not here
# WHY: the fake logs argv and the values it sees in its own environment; it never runs a container.
fake_runtime "$sx_bin/podman" 'printf "%s\n" "$@" > "$SX_LOG/argv"
printf "%s" "$IMAGE" > "$SX_LOG/envimg"
printf "FILE_TOKEN=%s\nKR_TOKEN=%s\nBOTH_TOKEN=%s\nHOST_TOKEN=%s\n" "$FILE_TOKEN" "$KR_TOKEN" "$BOTH_TOKEN" "$HOST_TOKEN" > "$SX_LOG/env"
exit 0'
fake_runtime "$sx_bin/docker" "exit 1"
# WHY: gh stands for every helper the launcher runs before the runtime; it must never inherit a secret value.
fake_runtime "$sx_bin/gh" 'printenv FILE_TOKEN KR_TOKEN IMAGE >> "$SX_LOG/gh-env"; echo gh-token-xyz'
# shellcheck disable=SC2016
fake_runtime "$sx_bin/secret-tool" 'printf "%s\n" "$*" >> "$SX_LOG/secret-tool"
case "$3" in missing) exit 1 ;; esac
printf "kr-secret-CCC-%s\n" "$3"'
sx_cfg="$sx_root/config.toml"
printf '%s\n' '[defaults]' 'data_env = "HOST_TOKEN"' "data_env_file = \"~/.config/siloai/secrets.env\"" \
  'data_keyring = "KR_TOKEN=service:ai.x,username:KR BOTH_TOKEN=service:both KR_MISSING=service:missing"' > "$sx_cfg"
chmod 600 "$sx_cfg"

sx_run() {  # <dir> <cfg> [VAR=val...] -- args
  local dir="$1" cfg="$2" vars=()
  shift 2
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do vars+=( "$1" ); shift; done
  shift
  (cd "$dir" && env -i HOME="$sx_home" PATH="$sx_bin:/usr/bin:/bin" SILOAI_CONFIG="$cfg" SILOAI_RUNTIME=podman \
    SX_LOG="$sx_log" ${vars[@]+"${vars[@]}"} bash "$REPO/run.sh" "$@" </dev/null 2>&1)
}
sx_reset() { rm -f "$sx_log"/argv "$sx_log"/env "$sx_log"/secret-tool; }

out="$(sx_run "$sx_work" "$sx_cfg" SILOAI_DRYRUN=1 HOST_TOKEN=host-secret-DDD -- claude)"
assert_contains "dry run: names and sources" "$out" "secret grants: BOTH_TOKEN(file) FILE_TOKEN(file) KR_MISSING(keyring) KR_TOKEN(keyring)"
assert_contains "dry run: lists the grant by name" "$out" "FILE_TOKEN"
for s in file-secret-AAA both-from-file-BBB kr-secret-CCC host-secret-DDD; do assert_absent "dry run: no value $s" "$out" "$s"; done
assert "dry run: secret-tool not called" test ! -e "$sx_log/secret-tool"

sx_reset
out="$(sx_run "$sx_work" "$sx_cfg" HOST_TOKEN=host-secret-DDD -- claude)"
args="$(cat "$sx_log/argv" 2>/dev/null)"
assert_contains "run: -e FILE_TOKEN by name" "$args" $'-e\nFILE_TOKEN'
assert_contains "run: -e KR_TOKEN by name" "$args" $'-e\nKR_TOKEN'
case "$args" in *=*secret*|*AAA*|*BBB*|*CCC*|*DDD*) fail "run: no value on the runtime argv" ;; *) ok "run: no value on the runtime argv" ;; esac
assert_contains "run: file value reaches the launcher env" "$(cat "$sx_log/env")" "FILE_TOKEN=file-secret-AAA"
assert_contains "run: file beats keyring" "$(cat "$sx_log/env")" "BOTH_TOKEN=both-from-file-BBB"
assert_contains "run: keyring value" "$(cat "$sx_log/env")" "KR_TOKEN=kr-secret-CCC-ai.x"
assert_contains "run: host env is forwarded" "$(cat "$sx_log/env")" "HOST_TOKEN=host-secret-DDD"
assert_contains "run: secret-tool gets attribute argv" "$(cat "$sx_log/secret-tool")" "lookup service ai.x username KR"
assert_contains "run: missing keyring entry warns by name" "$out" "KR_MISSING skipped"
assert_absent "run: keyring skipped output shows no value" "$out" "kr-secret"
assert_absent "run: BOTH_TOKEN never asked of the keyring" "$(cat "$sx_log/secret-tool")" "service both"

# host env beats the file
sx_reset
sx_run "$sx_work" "$sx_cfg" FILE_TOKEN=host-over-file -- claude >/dev/null
assert_contains "precedence: host env over file" "$(cat "$sx_log/env")" "FILE_TOKEN=host-over-file"

# a failing secret-tool warns by name and skips; the file grants still work (the not-installed case is a Go test:
# the host may have a real secret-tool on /usr/bin)
sx_reset; mv "$sx_bin/secret-tool" "$sx_root/secret-tool.keep"
fake_runtime "$sx_bin/secret-tool" "exit 1"
out="$(sx_run "$sx_work" "$sx_cfg" -- claude)"
assert_contains "failing secret-tool: warns by name" "$out" "KR_TOKEN skipped"
assert_contains "failing secret-tool: file still granted" "$(cat "$sx_log/env")" "FILE_TOKEN=file-secret-AAA"
assert_contains "failing secret-tool: keyring value empty" "$(cat "$sx_log/env")" "KR_TOKEN="$'\n'
mv "$sx_root/secret-tool.keep" "$sx_bin/secret-tool"

# refusals
sx_refuse() {
  local name="$1" cfg="$2" want="$3" rc
  out="$(sx_run "$sx_work" "$cfg" -- claude)"; rc=$?
  assert_eq "refuse $name: exit 2" "2" "$rc"
  assert_contains "refuse $name: message" "$out" "$want"
  assert_absent "refuse $name: no value" "$out" "file-secret-AAA"
}
sx_cfg_for() { printf '%s\n' '[defaults]' "data_env_file = \"$2\"" > "$sx_root/$1.toml"; chmod 600 "$sx_root/$1.toml"; printf '%s' "$sx_root/$1.toml"; }
cp "$sx_file" "$sx_home/loose.env"; chmod 644 "$sx_home/loose.env"
sx_refuse loose-mode "$(sx_cfg_for loose "$sx_home/loose.env")" "must be 0600"
ln -s "$sx_file" "$sx_home/link.env"
sx_refuse symlink "$(sx_cfg_for link "$sx_home/link.env")" "is a symlink"
sx_refuse missing "$(sx_cfg_for missing "$sx_home/none.env")" "does not exist"
cp "$sx_file" "$sx_work/in.env"; chmod 600 "$sx_work/in.env"
sx_refuse workspace "$(sx_cfg_for ws "$sx_work/in.env")" "inside the workspace"
printf 'export A=1\n' > "$sx_home/exp.env"; chmod 600 "$sx_home/exp.env"
sx_refuse malformed "$(sx_cfg_for exp "$sx_home/exp.env")" "line 1"
printf 'PATH=/evil\n' > "$sx_home/res.env"; chmod 600 "$sx_home/res.env"
sx_refuse reserved "$(sx_cfg_for res "$sx_home/res.env")" "reserved variable: PATH"

# isolated tier withholds everything
sx_reset
out="$(sx_run "$sx_work" "$sx_cfg" HOST_TOKEN=host-secret-DDD -- --isolated -- claude)"
assert_absent "isolated: no -e FILE_TOKEN" "$(cat "$sx_log/argv" 2>/dev/null)" "FILE_TOKEN"
assert_absent "isolated: no secret-tool call" "$(cat "$sx_log/secret-tool" 2>/dev/null)" "lookup"

# project variant allowlist filters env, file and keyring uniformly
sx_proj="$sx_root/proj"; mkdir -p "$sx_proj/.silo" "$sx_proj/w"
printf '%s\n' 'version: 1' 'workspace: cwd' 'variants:' '  research: {data_env: []}' '  pick: {data_env: [FILE_TOKEN, KR_TOKEN]}' > "$sx_proj/.silo/silo.yaml"
chmod 600 "$sx_proj/.silo/silo.yaml"
sx_reset
out="$(sx_run "$sx_proj/w" "$sx_cfg" SILOAI_DRYRUN=1 HOST_TOKEN=host-secret-DDD -- --variant research claude)"
assert_contains "variant data_env []: grants none" "$out" "grants env=none"
assert_absent "variant data_env []: no secret grants line" "$out" "secret grants"
sx_reset
sx_run "$sx_proj/w" "$sx_cfg" HOST_TOKEN=host-secret-DDD -- --variant research claude >/dev/null
assert_absent "variant data_env []: no secret-tool call" "$(cat "$sx_log/secret-tool" 2>/dev/null)" "lookup"
assert_absent "variant data_env []: no -e of a secret" "$(cat "$sx_log/argv" 2>/dev/null)" "_TOKEN"
sx_reset
out="$(sx_run "$sx_proj/w" "$sx_cfg" SILOAI_DRYRUN=1 HOST_TOKEN=host-secret-DDD -- --variant pick claude)"
assert_contains "variant allowlist: keeps listed file and keyring names" "$out" "secret grants: FILE_TOKEN(file) KR_TOKEN(keyring)"
assert_absent "variant allowlist: drops BOTH_TOKEN" "$(grep "secret grants" <<< "$out")" "BOTH_TOKEN"
sx_run "$sx_proj/w" "$sx_cfg" -- --variant pick claude >/dev/null
assert_contains "variant allowlist: listed file value" "$(cat "$sx_log/env")" "FILE_TOKEN=file-secret-AAA"
assert_contains "variant allowlist: BOTH_TOKEN withheld" "$(cat "$sx_log/env")" "BOTH_TOKEN="$'\n'

# helpers run before the runtime never inherit a secret; the value is exported for the runtime process only
sx_reset; rm -f "$sx_log/gh-env"
printf '%s\n' '[defaults]' 'data_env_file = "~/.config/siloai/secrets.env"' 'data_gh = true' > "$sx_root/gh.toml"; chmod 600 "$sx_root/gh.toml"
sx_run "$sx_work" "$sx_root/gh.toml" -- claude >/dev/null
assert_eq "helpers: gh never inherits a secret value" "" "$(cat "$sx_log/gh-env" 2>/dev/null)"
assert_contains "helpers: the runtime still gets the value" "$(cat "$sx_log/env")" "FILE_TOKEN=file-secret-AAA"

# a secret named like a launcher global is not mistaken for a host value
printf 'IMAGE=file-image-value\n' > "$sx_home/img.env"; chmod 600 "$sx_home/img.env"
sx_reset
sx_run "$sx_work" "$(sx_cfg_for img "$sx_home/img.env")" -- claude >/dev/null
assert_contains "launcher globals: -e IMAGE by name" "$(cat "$sx_log/argv")" $'-e\nIMAGE'
out="$(sx_run "$sx_work" "$(sx_cfg_for img "$sx_home/img.env")" SILOAI_DRYRUN=1 -- claude)"
assert_contains "launcher globals: a dry run reports the file source, not env" "$out" "secret grants: IMAGE(file)"
assert_eq "launcher globals: the file value reaches the runtime" "file-image-value" "$(cat "$sx_log/envimg" 2>/dev/null)"

# [agent.<name>] overrides [defaults]
printf 'AGENT_ONLY=agent-secret-EEE\n' > "$sx_home/agent.env"; chmod 600 "$sx_home/agent.env"
printf '%s\n' '[defaults]' "data_env_file = \"$sx_file\"" '[agent.claude]' "data_env_file = \"$sx_home/agent.env\"" 'data_keyring = ""' > "$sx_root/agent.toml"
chmod 600 "$sx_root/agent.toml"
out="$(sx_run "$sx_work" "$sx_root/agent.toml" SILOAI_DRYRUN=1 -- claude)"
assert_contains "agent override: the agent file wins" "$out" "secret grants: AGENT_ONLY(file)"
assert_absent "agent override: the default file is not read" "$out" "FILE_TOKEN"
assert_absent "agent override: no value" "$out" "agent-secret-EEE"

# legacy profile: both settings are ignored with a notice
out="$(sx_run "$sx_work" "$sx_cfg" SILOAI_DATA_PROFILE=legacy SILOAI_DRYRUN=1 -- claude)"
assert_contains "legacy: notice" "$out" "apply to the scoped and project data profiles only"
assert_absent "legacy: no secret grants" "$out" "secret grants"

# a project launched from a subdirectory: the file is checked against the planned workspace (the git root), not $PWD
sx_g="$sx_root/repo"; mkdir -p "$sx_g/sub"
printf 'ROOT_TOKEN=root-secret-FFF\n' > "$sx_g/root.env"; chmod 600 "$sx_g/root.env"
sx_gr="$(cd "$sx_g/sub" && HERE="$REPO" DATA_PROFILE=project DATA_ENV_NAMES="ROOT_TOKEN" DATA_WORKSPACE="$sx_g" DATA_TREE="" \
  DATA_SECRET_FILE="$sx_g/root.env" DATA_SECRET_KEYRING="" DATA_SECRET_LIST=$'ROOT_TOKEN file\n' HOME="$sx_home" \
  bash -c '. "$HERE/lib/common.sh"; . "$HERE/lib/launch.sh"; . "$HERE/lib/data-policy.sh"
  siloai_data_secret_filter || echo "rc=$?"' 2>&1)"
assert_contains "git-root: refused as inside the workspace" "$sx_gr" "inside the workspace"
assert_contains "git-root: the filter fails" "$sx_gr" "rc=2"
assert_absent "git-root: no value" "$sx_gr" "root-secret-FFF"
sx_filter() {  # <tree> <workspace> <home> — the project filter with a file under <tree>
  (cd "$sx_g/sub" && HERE="$REPO" DATA_PROFILE=project DATA_ENV_NAMES="ROOT_TOKEN" DATA_TREE="$1" DATA_WORKSPACE="$2" DATA_HOME="$3" \
    DATA_SECRET_FILE="$sx_g/root.env" DATA_SECRET_KEYRING="" DATA_SECRET_LIST=$'ROOT_TOKEN file\n' HOME="$sx_home" \
    bash -c '. "$HERE/lib/common.sh"; . "$HERE/lib/launch.sh"; . "$HERE/lib/data-policy.sh"
    siloai_data_secret_filter && echo ok || echo "rc=$?"' 2>&1)
}
mkdir -p "$sx_root/elsewhere/ws"
assert_eq "filter: an unmounted ancestor tree holding the file is accepted" "ok" "$(sx_filter "$sx_g" "$sx_root/elsewhere/ws" "")"
assert_contains "filter: a project home holding the file is refused" "$(sx_filter "$sx_root/elsewhere" "$sx_root/elsewhere/ws" "$sx_g")" "rc=2"

# a failed resolution fails closed (a helper that never sends its end record)
sx_fc="$(cd "$sx_work" && HERE="$REPO" DATA_PROFILE=scoped DATA_ENV_NAMES="FILE_TOKEN" DATA_SECRET_LIST=$'FILE_TOKEN file\n' \
  bash -c '. "$HERE/lib/common.sh"; . "$HERE/lib/launch.sh"; siloai_core() { printf "FILE_TOKEN\0partial\0"; }
  siloai_env_collect gw || echo "rc=$? set=${ENV_SET[*]-} val=${_SILOAI_SECRET_VAL_FILE_TOKEN-}"' 2>&1)"
assert_contains "fail closed: a stream without its end record returns 2" "$sx_fc" "rc=2"
assert_contains "fail closed: it names no value" "$sx_fc" "could not resolve the granted secrets"
assert_absent "fail closed: nothing is stored" "$sx_fc" "val=partial"

if [ "$sx_test_standalone" = 1 ]; then t_summary; fi
