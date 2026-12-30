#!/usr/bin/env bash

pr_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  pr_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

pr_root="$(mktemp -d)"
# shellcheck disable=SC2031 # WHY: each phase owns its cleanup list, including when t_job runs it in a subshell.
T_TMP+=("$pr_root")
pr_root="$(cd "$pr_root" && pwd -P)"
pr_home="$pr_root/home"
pr_reg="$pr_home/.config/siloai/projects"
pr_state="$pr_home/.local/state/siloai/projects"
mkdir -p "$pr_home/Projekty/dyson/src/deep" "$pr_home/Projekty/.silo"
chmod 700 "$pr_home"
git -C "$pr_home/Projekty/dyson" init -q
printf 'version: 1\nworkspace: cwd\n' > "$pr_home/Projekty/.silo/silo.yaml"
chmod 600 "$pr_home/Projekty/.silo/silo.yaml"
pr_dyson="$pr_home/Projekty/dyson"

pr_env() {
  env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE -u SILOAI_LAYER -u SILOAI_VARIANT -u XDG_CONFIG_HOME -u XDG_STATE_HOME \
    -u SILOAI_AUTH_SCAN_ROOTS HOME="$pr_home" SILOAI_NO_INIT_PROMPT=1 "$@"
}
pr_silo() { local dir="$1"; shift; (cd "$dir" && pr_env "$REPO/silo" "$@" 2>&1); }
pr_core() { pr_env "$REPO/dist/silo-core" "$@" 2>&1; }

out="$(pr_silo "$pr_dyson/src/deep" init --register --no-auth-prompt)"; rc=$?
assert_eq       "init --register: exit 0" "0" "$rc"
assert_contains "init --register: config created" "$out" "created $pr_reg/dyson/silo.yaml"
assert          "init --register: Containerfile created" test -f "$pr_reg/dyson/Containerfile"
assert_eq       "init --register: config dir 0700" "700" "$(stat -c %a "$pr_reg/dyson")"
assert_eq       "init --register: silo.yaml 0600" "600" "$(stat -c %a "$pr_reg/dyson/silo.yaml")"
assert_eq       "init --register: state dir 0700" "700" "$(stat -c %a "$pr_state/dyson")"
assert_eq       "init --register: shared home 0700" "700" "$(stat -c %a "$pr_state/dyson/.silo-home")"
assert_contains "init --register: workspace_path is the Git root" "$(cat "$pr_reg/dyson/silo.yaml")" "workspace_path: \"$pr_dyson\""
assert_absent   "init --register: a Git root keeps workspace: git-root" "$(cat "$pr_reg/dyson/silo.yaml")" "workspace: cwd"
assert_eq       "init --register: target repo untouched" "" "$(git -C "$pr_dyson" status --porcelain --ignored)"
assert          "init --register: no .silo in the repo" test ! -e "$pr_dyson/.silo"
out="$(pr_silo "$pr_dyson" init --register --no-auth-prompt)"; rc=$?
assert_eq       "init --register: refuses an existing name" "2" "$rc"
assert_contains "init --register: names the existing config" "$out" "already exists"
out="$(pr_silo "$pr_dyson" init --register other --no-auth-prompt)"; rc=$?
assert_eq       "init --register: refuses a second claim on the same directory" "2" "$rc"
assert_contains "init --register: names the claimant" "$out" "registered project 'dyson'"
assert          "init --register: refused claim wrote nothing" test ! -e "$pr_reg/other"
mkdir -p "$pr_home/plain"
out="$(pr_silo "$pr_root" init --register plainproj "$pr_home/plain" --no-auth-prompt)"; rc=$?
assert_eq       "init --register NAME DIR: exit 0" "0" "$rc"
assert_contains "init --register: outside Git sets workspace: cwd" "$(cat "$pr_reg/plainproj/silo.yaml")" "workspace: cwd"
out="$(pr_silo "$pr_root" init --register "$pr_home" --no-auth-prompt)"; rc=$?
assert_eq       "init --register: refuses the host home" "2" "$rc"
out="$(pr_silo "$pr_root" init --register BadName "$pr_home/plain" --no-auth-prompt)"; rc=$?
assert_eq       "init --register: refuses an invalid name" "2" "$rc"
assert_eq "find: registered workspace from a subdirectory" "$pr_dyson" "$(pr_core project_home find --start "$pr_dyson/src/deep")"
assert_eq "find: the parent .silo outside the registered workspace" "$pr_home/Projekty" "$(pr_core project_home find --start "$pr_home/Projekty")"
pr_plan() { pr_core project_home plan --home "$pr_home" --start "$1"; }
plan="$(pr_plan "$pr_dyson/src/deep")"; rc=$?
assert_eq "plan: exit 0" "0" "$rc"
assert_eq "plan: tree is the registered workspace" "$pr_dyson" "$(jq -r .tree <<< "$plan")"
assert_eq "plan: config dir is the registry entry" "$pr_reg/dyson" "$(jq -r .silo_dir <<< "$plan")"
assert_eq "plan: home is in the state dir" "$pr_state/dyson/.silo-home" "$(jq -r .home <<< "$plan")"
assert_eq "plan: image name from the registry name" "silo-dyson-" "$(jq -r .derived_image <<< "$plan" | cut -c1-11)"

pr_other_home="$pr_root/other-home"; mkdir -m 700 "$pr_other_home"
sed 's|^workspace_path:.*|workspace_path: ~/Projekty/dyson|' "$pr_reg/dyson/silo.yaml" >"$pr_root/home-path.yaml"
cat "$pr_root/home-path.yaml" >"$pr_reg/dyson/silo.yaml"
out="$(pr_env env HOME="$pr_other_home" XDG_CONFIG_HOME="$pr_home/.config" XDG_STATE_HOME="$pr_home/.local/state" \
  "$REPO/dist/silo-core" project_home plan --home "$pr_home" --start "$pr_dyson/src" 2>&1)"; rc=$?
assert_eq "explicit plan host home: exit 0" 0 "$rc"
assert_eq "explicit plan host home: selects state home" "$pr_state/dyson/.silo-home" "$(jq -r .home <<<"$out")"
assert_eq "explicit plan host home: selects derived image" "$(jq -r .derived_image <<<"$plan")" "$(jq -r .derived_image <<<"$out")"

pr_bad_workspace="$pr_home/new-workspace"; mkdir -m 700 "$pr_bad_workspace"
for pr_bad_state in mode symlink; do
  if [ "$pr_bad_state" = mode ]; then
    chmod 770 "$pr_state"
    pr_state_error="not writable by group/others"
  else
    mv "$pr_state" "$pr_state.real"
    ln -s "$pr_state.real" "$pr_state"
    pr_state_error="not a symlink"
  fi
  out="$(pr_core project_home plan --home "$pr_home" --start "$pr_dyson")"; rc=$?
  assert_eq "state registry $pr_bad_state (core): plan refused" 2 "$rc"
  assert_contains "state registry $pr_bad_state (core): plan diagnosis" "$out" "$pr_state_error"
  out="$(pr_core home_snapshot sync --dry-run --start "$pr_dyson")"; rc=$?
  assert_eq "state registry $pr_bad_state (core): dry-run sync refused" 2 "$rc"
  assert_contains "state registry $pr_bad_state (core): sync diagnosis" "$out" "$pr_state_error"
  out="$(pr_core home_snapshot init --register rejected "$pr_bad_workspace" --no-auth-prompt)"; rc=$?
  assert_eq "state registry $pr_bad_state (core): registration refused" 2 "$rc"
  assert_contains "state registry $pr_bad_state (core): init diagnosis" "$out" "$pr_state_error"
  assert "state registry $pr_bad_state (core): no config created" test ! -e "$pr_reg/rejected"
  if [ "$pr_bad_state" = mode ]; then
    chmod 700 "$pr_state"
  else
    rm -f "$pr_state"
    mv "$pr_state.real" "$pr_state"
  fi
done

dry="$(SILOAI_DRYRUN=1 pr_silo "$pr_dyson/src/deep" c claude)"; rc=$?
assert_eq       "silo c (dry run): exit 0" "0" "$rc"
assert_contains "silo c: state home mounted at /home/dev" "$dry" "-v $pr_state/dyson/.silo-home:/home/dev "
assert_contains "silo c: the Git root is the workspace" "$dry" "-v $pr_dyson:$pr_dyson "
assert_absent   "silo c: the registry is never mounted" "$dry" "$pr_reg"
assert_absent   "silo c: the parent tree's home is not mounted" "$dry" "$pr_home/Projekty/.silo-home:"
dry="$(SILOAI_DRYRUN=1 pr_silo "$pr_dyson/src/deep" vm claude)"; rc=$?
assert_eq       "silo vm (dry run): exit 0" "0" "$rc"
assert_contains "silo vm: state home shared" "$dry" "$pr_state/dyson/.silo-home"
assert_contains "silo vm: the project Containerfile applies to containers only" "$dry" "$pr_reg/dyson/Containerfile apply to container launches only"
assert_absent   "silo vm: the registry is never shared" "$(grep -v 'apply to container launches only' <<< "$dry")" "$pr_reg"

out="$(SILOAI_LAYER=base pr_silo "$pr_dyson/src" build --context-only)"; rc=$?
assert_eq       "silo build --context-only: exit 0" "0" "$rc"
assert          "silo build: context in the registry entry" test -f "$pr_reg/dyson/build/Containerfile"
assert          "silo build: nothing written to the workspace" test ! -e "$pr_dyson/.silo"
out="$(pr_silo "$pr_dyson/src" home sync --dry-run)"; rc=$?
assert_eq       "silo home sync --dry-run: exit 0" "0" "$rc"
assert_contains "silo home sync: reports the state home" "$out" "dry run: $pr_state/dyson/.silo-home:"
out="$(pr_silo "$pr_dyson/src" snapshot list)"; rc=$?
assert_eq       "silo snapshot list: exit 0" "0" "$rc"
mkdir -p "$pr_state/dyson/.silo-home/.claude"; printf '{"claudeAiOauth":{}}' > "$pr_state/dyson/.silo-home/.claude/.credentials.json"
chmod 700 "$pr_state/dyson/.silo-home/.claude"; chmod 600 "$pr_state/dyson/.silo-home/.claude/.credentials.json"
out="$(pr_silo "$pr_root" auth list)"; rc=$?
assert_eq       "silo auth list: exit 0" "0" "$rc"
assert_contains "silo auth list: lists the registered project" "$out" "$pr_dyson"
out="$(pr_silo "$pr_dyson/src" auth status .)"; rc=$?
assert_eq       "silo auth status: exit 0" "0" "$rc"
assert_contains "silo auth status: the registered workspace" "$out" "$pr_dyson: separate credentials"
out="$(pr_core auth_clone status "$pr_state/dyson/.silo-home")"; rc=$?
assert_eq       "auth status by home path: exit 0" "0" "$rc"
assert_contains "auth status by home path: labels the workspace" "$out" "$pr_dyson"

pr_bin="$pr_root/bin"; mkdir -p "$pr_bin" "$pr_home/.claude"; chmod 700 "$pr_home/.claude"
printf '#!/usr/bin/env bash\nexit 0\n' > "$pr_bin/podman"; chmod +x "$pr_bin/podman"
printf '{"claudeAiOauth":{"accessToken":"HOST-212","expiresAt":4102444800000}}' > "$pr_home/.claude/.credentials.json"
chmod 700 "$pr_home/.claude"; chmod 600 "$pr_home/.claude/.credentials.json"
out="$(PATH="$pr_bin:$PATH" SILOAI_RUNTIME=podman pr_silo "$pr_dyson/src/deep" auth refresh --agent claude --dry-run)"; rc=$?
assert_eq       "silo auth refresh --dry-run: exit 0" "0" "$rc"
assert_contains "silo auth refresh: targets the registered workspace" "$out" "-> $pr_dyson"
assert_contains "silo auth refresh: plans the claude login" "$out" "claude .claude/.credentials.json: replace"
assert_absent   "silo auth refresh: no token text" "$out" "HOST-212"
out="$(PATH="$pr_bin:$PATH" SILOAI_RUNTIME=podman pr_silo "$pr_dyson/src/deep" auth refresh --agent claude --yes)"; rc=$?
assert_eq       "silo auth refresh --yes: exit 0" "0" "$rc"
assert_contains "silo auth refresh: wrote the state home" "$(cat "$pr_state/dyson/.silo-home/.claude/.credentials.json")" "HOST-212"
assert          "silo auth refresh: provenance in the registry entry" test -f "$pr_reg/dyson/auth-source.json"
assert          "silo auth refresh: nothing written to the workspace" test ! -e "$pr_dyson/.silo-home"

pr_tie() { mkdir -p "$pr_dyson/.silo"; printf 'version: 1\n' > "$pr_dyson/.silo/silo.yaml"; chmod 600 "$pr_dyson/.silo/silo.yaml"; }
pr_tie
out="$(pr_core project_home find --start "$pr_dyson/src")"; rc=$?
assert_eq       "tie: in-tree and registered at one root fail closed" "2" "$rc"
assert_contains "tie: names the registered project" "$out" "registered project 'dyson'"
assert_contains "tie: names the in-tree config" "$out" "in-tree $pr_dyson/.silo/silo.yaml"
out="$(SILOAI_DRYRUN=1 pr_silo "$pr_dyson/src" c claude)"; rc=$?
assert_eq       "tie: launch refused" "2" "$rc"
assert_contains "tie: dry-run launch prints the discovery error" "$out" "ambiguous project"
pr_tie_bin="$pr_root/tie-bin"; mkdir "$pr_tie_bin"
cat >"$pr_tie_bin/podman" <<'SH'
#!/usr/bin/env bash
printf 'runtime called\n' >> "$PR_RUNTIME_LOG"
exit 1
SH
chmod +x "$pr_tie_bin/podman"
out="$(PATH="$pr_tie_bin:$PATH" PR_RUNTIME_LOG="$pr_root/tie-runtime.log" SILOAI_RUNTIME=podman pr_silo "$pr_dyson/src" c claude)"; rc=$?
assert_eq "tie: noninteractive launch refused" 2 "$rc"
assert_contains "tie: noninteractive launch prints the discovery error" "$out" "ambiguous project"
assert "tie: no runtime image lookup" test ! -e "$pr_root/tie-runtime.log"
out="$(pr_env python3 "$T_HERE/pty_run.py" --cwd "$pr_dyson/src" --timeout 10 -- \
  env -u SILOAI_NO_INIT_PROMPT SILOAI_RUNTIME=podman "$REPO/silo" c claude 2>&1)"; rc=$?
assert_eq "tie: interactive launch refused" 2 "$rc"
assert_contains "tie: interactive launch prints the discovery error" "$out" "ambiguous project"
assert_absent "tie: interactive launch never offers init" "$out" "Choice [i/r/n]"
rm -rf "$pr_dyson/.silo"

cp -a "$pr_reg/dyson" "$pr_reg/dyson2"
out="$(pr_core project_home find --start "$pr_dyson")"; rc=$?
assert_eq       "tie: two registered projects on one path fail closed" "2" "$rc"
assert_contains "tie: names both registry entries" "$out" "'dyson2'"
rm -rf "$pr_reg/dyson2"

mkdir -p "$pr_reg/broken"; printf 'version: 1\nworkspace_path: /nonexistent-212\nbogus: [\n' > "$pr_reg/broken/silo.yaml"
chmod 700 "$pr_reg/broken"; chmod 600 "$pr_reg/broken/silo.yaml"
out="$(pr_core project_home find --start "$pr_dyson/src")"; rc=$?
assert_eq       "broken unrelated entry: launch still resolves" "0" "$rc"
assert_contains "broken unrelated entry: warns" "$out" "ignoring registry entry $pr_reg/broken"
printf 'version: 1\nworkspace_path: %s\nbogus: 1\n' "$pr_dyson" > "$pr_reg/broken/silo.yaml"
out="$(pr_core project_home find --start "$pr_dyson/src")"; rc=$?
assert_eq       "broken entry claiming the workspace: fails closed" "2" "$rc"
assert_contains "broken entry claiming the workspace: says why" "$out" "registry entry 'broken' claims"
rm -rf "$pr_reg/broken"

mkdir -p "$pr_root/elsewhere"; cp -a "$pr_reg/plainproj" "$pr_root/elsewhere/linked"; ln -s "$pr_root/elsewhere/linked" "$pr_reg/linked"
out="$(pr_core project_home find --start "$pr_home/Projekty")"; rc=$?
assert_contains "symlinked project dir: ignored with a warning" "$out" "must be a real directory, not a symlink"
rm -f "$pr_reg/linked"
chmod 620 "$pr_reg/plainproj/silo.yaml"
out="$(pr_core project_home find --start "$pr_home/plain")"; rc=$?
assert_eq       "group-writable silo.yaml claiming the workspace: fails closed" "2" "$rc"
assert_contains "group-writable silo.yaml: says why" "$out" "group/world writable"
out="$(pr_core project_home find --start "$pr_home/Projekty")"; rc=$?
assert_eq       "group-writable silo.yaml elsewhere: launch still resolves" "0" "$rc"
assert_contains "group-writable silo.yaml elsewhere: warns" "$out" "ignoring registry entry $pr_reg/plainproj"
chmod 600 "$pr_reg/plainproj/silo.yaml"
chmod 775 "$pr_reg"
out="$(pr_core project_home find --start "$pr_home/plain")"; rc=$?
assert_eq       "group-writable registry: fails closed" "2" "$rc"
chmod 700 "$pr_reg"

printf 'version: 1\nworkspace: cwd\nworkspace_path: /tmp\n' > "$pr_home/Projekty/.silo/silo.yaml"
out="$(pr_plan "$pr_home/Projekty")"; rc=$?
assert_eq       "in-tree workspace_path: refused" "2" "$rc"
assert_contains "in-tree workspace_path: says where it belongs" "$out" "workspace_path is valid only in a registered project"
printf 'version: 1\nworkspace: cwd\n' > "$pr_home/Projekty/.silo/silo.yaml"

mkdir -p "$pr_reg/nopath"; printf 'version: 1\n' > "$pr_reg/nopath/silo.yaml"; chmod 700 "$pr_reg/nopath"; chmod 600 "$pr_reg/nopath/silo.yaml"
assert_contains "registered without workspace_path: warns" "$(pr_core project_home find --start "$pr_home/plain")" "needs workspace_path"
printf 'version: 1\nworkspace_path: ~/.ssh\n' > "$pr_reg/nopath/silo.yaml"; mkdir -p "$pr_home/.ssh"
assert_contains "workspace_path in a private host dir: refused" "$(pr_core project_home find --start "$pr_home/plain")" "inside the private host directory"
printf 'version: 1\nworkspace_path: %s\n' "$pr_state/plainproj" > "$pr_reg/nopath/silo.yaml"
assert_contains "workspace_path overlapping a state dir: refused" "$(pr_core project_home find --start "$pr_home/plain")" "private host directory"
rm -rf "$pr_reg/nopath"

mkdir -m 700 "$pr_reg/incomplete" "$pr_reg/fifo"
mkfifo "$pr_reg/fifo/silo.yaml"
out="$(cd "$pr_dyson" && pr_env timeout 10 "$REPO/silo" home sync --dry-run 2>&1)"; rc=$?
assert_eq "invalid entries: sync completes" 0 "$rc"
assert_contains "incomplete entry: warns" "$out" "ignoring registry entry $pr_reg/incomplete"
assert_contains "FIFO entry: warns" "$out" "ignoring registry entry $pr_reg/fifo"
out="$(pr_env timeout 10 "$REPO/dist/silo-core" project_home find --start "$pr_dyson" 2>&1)"; rc=$?
assert_eq "FIFO entry (Python): discovery completes" 0 "$rc"
assert_contains "FIFO entry (Python): warns" "$out" "ignoring registry entry $pr_reg/fifo"
rm -rf "$pr_reg/incomplete" "$pr_reg/fifo"

pr_xdg="$pr_root/xdg"; mkdir -p "$pr_xdg/config" "$pr_xdg/state"
out="$(cd "$pr_home/plain" && env -u SILOAI_DATA_PROFILE HOME="$pr_home" XDG_CONFIG_HOME="$pr_xdg/config" XDG_STATE_HOME="$pr_xdg/state" \
  "$REPO/dist/silo-core" home_snapshot init --register xdgproj --no-auth-prompt 2>&1)"; rc=$?
assert_eq       "XDG_CONFIG_HOME: init --register honours it" "0" "$rc"
assert          "XDG_CONFIG_HOME: config written there" test -f "$pr_xdg/config/siloai/projects/xdgproj/silo.yaml"
assert          "XDG_STATE_HOME: state written there" test -d "$pr_xdg/state/siloai/projects/xdgproj/.silo-home"

[ "$pr_standalone" = 0 ] || t_summary
