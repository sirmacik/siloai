#!/usr/bin/env bash
# 42-project-snapshot.sh — `workspace: snapshot` project variants (ticket-078, adr-007): schema, dry run,
# per-run private snapshot mounted at the workspace path, refusals without live fallback, review/diff/drop
# that never write the live project, and one live podman case.
# Standalone: bash test/42-project-snapshot.sh   (test.sh quick sources it with SILOAI_SNAPSHOT_OFFLINE=1,
# which skips the live podman case)

ps_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  ps_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

ps_root="$(mktemp -d)"; T_TMP+=("$ps_root")
ps_root="$(cd "$ps_root" && pwd -P)"
ps_host="$ps_root/host-home"; ps_state="$ps_root/state"; mkdir -p "$ps_host" "$ps_state"
ps_fake="$ps_root/fakebin"; ps_calls="$ps_root/podman-calls"; mkdir -p "$ps_fake"
# WHY: refusal cases run the real (non-dry) launcher; a stub podman proves the launch stops before the runtime.
fake_runtime "$ps_fake/podman" "echo \"\$*\" >> $(printf %q "$ps_calls")"

ps_git() { git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main -C "$@"; }
ps_tree() {
  mkdir -p "$1/.silo" "$1/repo/sub"
  printf '%s\n' "$2" > "$1/.silo/silo.yaml"; chmod 600 "$1/.silo/silo.yaml"
}
ps_project() {
  local repo="$1/repo"
  ps_git "$repo" init -q
  printf 'tracked\n' > "$repo/tracked.txt"; printf 'old\n' > "$repo/sub/keep.txt"; printf 'gone\n' > "$repo/deleted.txt"
  printf '\0\1bin' > "$repo/blob.bin"
  ps_git "$repo" add . && ps_git "$repo" commit -qm init
  printf 'staged\n' > "$repo/tracked.txt"; ps_git "$repo" add tracked.txt
  printf 'unstaged\n' >> "$repo/tracked.txt"
  printf 'untracked\n' > "$repo/untracked.txt"
  rm "$repo/deleted.txt"
  printf 'SECRET=1\n' > "$repo/.env"
}
ps_env() { env -u SILOAI_DATA_PROFILE HOME="$ps_host" XDG_STATE_HOME="${ps_xdg:-$ps_state}" "$@"; }
ps_run() { local dir="$1"; shift; (cd "$dir" && ps_env "$REPO/run.sh" "$@" 2>&1); }
ps_dry() { local dir="$1"; shift; SILOAI_DRYRUN=1 ps_run "$dir" "$@"; }
ps_stub() { local dir="$1"; shift; (cd "$dir" && PATH="$ps_fake:$PATH" ps_env "$REPO/run.sh" "$@" 2>&1); }
ps_silo() { local dir="$1"; shift; (cd "$dir" && ps_env "$REPO/silo" snapshot "$@" 2>&1); }
ps_snap_yaml=$'version: 1\nvariants:\n  snap: {workspace: snapshot}\n  live: {}'

assert "security-workspace.py passes" python3 -I "$REPO/test/security-workspace.py"

# schema
ps_bad() {
  local name="$1" body="$2" want="$3" out rc
  ps_tree "$ps_root/schema" "$body"
  out="$(ps_dry "$ps_root/schema/repo" claude)"; rc=$?
  assert_eq "schema: $name exits 2" "2" "$rc"
  assert_contains "schema: $name message" "$out" "$want"
}
ps_base=$'version: 1\nworkspace: cwd'
ps_bad "workspace value"   "$ps_base"$'\nvariants:\n  s: {workspace: cwd}' "variants.s.workspace must be live or snapshot"
ps_bad "exclude needs snapshot" "$ps_base"$'\nvariants:\n  s: {workspace_exclude: [x]}' "workspace_exclude needs workspace: snapshot"
ps_bad "exclude not a list" "$ps_base"$'\nvariants:\n  s: {workspace: snapshot, workspace_exclude: x}' "workspace_exclude must be a list"
ps_bad "exclude traversal" "$ps_base"$'\nvariants:\n  s: {workspace: snapshot, workspace_exclude: [../x]}' "must be a normalized workspace-relative pattern"
ps_bad "exclude absolute"  "$ps_base"$'\nvariants:\n  s: {workspace: snapshot, workspace_exclude: [/etc]}' "must be a normalized workspace-relative pattern"
ps_bad "top-level snapshot source" $'version: 1\nworkspace: snapshot' "workspace must be git-root or cwd"
ps_tree "$ps_root/schema" "$ps_base"$'\nvariants:\n  s: {workspace: snapshot, workspace_exclude: [vendor/*], home: none, harden: true, network: none}'
assert_eq "schema: snapshot with home/harden/network accepted" "0" "$(SILOAI_VARIANT=s ps_dry "$ps_root/schema/repo" claude >/dev/null; echo $?)"

# dry run: planned path printed, snapshot mounted at the workspace path, nothing created
dr="$ps_root/dry"; ps_tree "$dr" "$ps_snap_yaml"; ps_project "$dr"
live_out="$(ps_dry "$dr/repo/sub" claude)"
assert_contains "dry: default variant mounts the live workspace" "$live_out" "-v $dr/repo:$dr/repo "
assert_absent   "dry: default variant has no snapshot line" "$live_out" "workspace=snapshot"
out="$(SILOAI_VARIANT=snap ps_dry "$dr/repo/sub" claude)"; rc=$?
assert_eq       "dry: snapshot variant exits 0" "0" "$rc"
ps_key="$(printf '%s' "$dr" | sha256sum | cut -c1-16)"
assert_contains "dry: planned path under XDG_STATE_HOME" "$out" "workspace=snapshot would create $ps_state/siloai/snapshots/$ps_key/snap-"
assert_contains "dry: snapshot mounted at the workspace path" "$out" "/snapshot/workspace:$dr/repo "
assert_absent   "dry: live workspace not mounted" "$out" "-v $dr/repo:$dr/repo"
assert_contains "dry: working directory unchanged" "$out" "-w $dr/repo/sub "
assert          "dry: nothing created under the state root" test -z "$(ls -A "$ps_state")"
assert_contains "dry: silo @snap continues into the runner dry run" \
  "$(cd "$dr/repo" && SILOAI_DRYRUN=1 ps_env "$REPO/silo" @snap c 2>&1)" "workspace=snapshot would create"
assert          "dry: silo dry run creates nothing" test -z "$(ls -A "$ps_state")"

# real launch with a stub runtime: snapshot created, only workspace/ mounted
: > "$ps_calls"
out="$(SILOAI_VARIANT=snap ps_stub "$dr/repo/sub" claude)"; rc=$?
assert_eq       "launch: exit 0 with stub runtime" "0" "$rc"
run_id="$(printf '%s\n' "$out" | sed -n 's/.*workspace snapshot \([^;]*\);.*/\1/p')"
run_dir="$ps_state/siloai/snapshots/$ps_key/$run_id"
assert          "launch: run id reported" test -n "$run_id"
assert          "launch: run directory exists" test -d "$run_dir"
assert_eq       "launch: run directory is 0700" "700" "$(stat -c %a "$run_dir" 2>/dev/null)"
assert_eq       "launch: tree state directory is 0700" "700" "$(stat -c %a "$ps_state/siloai/snapshots/$ps_key" 2>/dev/null)"
calls="$(cat "$ps_calls")"
assert_contains "launch: runtime mounts only the snapshot workspace" "$calls" "-v $run_dir/snapshot/workspace:$dr/repo "
assert_absent   "launch: baseline not mounted" "$calls" "baseline"
assert_absent   "launch: manifest not mounted" "$calls" "manifest.json"
assert_absent   "launch: live workspace not mounted" "$calls" "-v $dr/repo:$dr/repo"
gw="$run_dir/snapshot/workspace"
assert_eq       "snapshot: working copy of a staged+unstaged file" $'staged\nunstaged' "$(cat "$gw/tracked.txt" 2>/dev/null)"
assert_eq       "snapshot: untracked file copied" "untracked" "$(cat "$gw/untracked.txt" 2>/dev/null)"
assert          "snapshot: deleted tracked file absent" test ! -e "$gw/deleted.txt"
assert          "snapshot: binary file copied" cmp -s "$dr/repo/blob.bin" "$gw/blob.bin"
assert          "snapshot: .env excluded" test ! -e "$gw/.env"
assert          "snapshot: no .git in the guest copy" test ! -e "$gw/.git"
assert          "snapshot: workdir exists in the copy" test -d "$gw/sub"
assert          "snapshot: staged blob kept host-side" grep -rqx staged "$run_dir/snapshot/staged"
assert_contains "list: shows the run" "$(ps_silo "$dr/repo" list)" "$run_id  agent=claude"

# the agent's changes (written into the snapshot as the container would) reach only the review tree
printf 'agent\n' > "$gw/new.txt"
printf 'agent edit\n' > "$gw/sub/keep.txt"
printf 'guest\n' > "$gw/untracked.txt"
printf '\0\2bin' > "$gw/blob.bin"
printf 'host edit\n' > "$dr/repo/untracked.txt"
before="$(cd "$dr/repo" && find . -path ./.git -prune -o -type f -print0 | sort -z | xargs -0 sha256sum)"
git_before="$(ps_git "$dr/repo" status --porcelain=v1; ps_git "$dr/repo" diff --cached)"
out="$(ps_silo "$dr/repo" review "$run_id")"; rc=$?
assert_eq       "review: exit 0" "0" "$rc"
assert_contains "review: report path printed" "$out" "report:      $run_dir/review/report.json"
assert_contains "review: concurrent host edit is a conflict" "$out" "conflict:    untracked.txt"
assert_contains "review: live project untouched message" "$out" "The live project was not modified"
report="$(cat "$run_dir/review/report.json" 2>/dev/null)"
assert_contains "review: agent's new file in the report" "$report" '"path": "new.txt"'
assert_contains "review: agent's edit in the report" "$report" '"path": "sub/keep.txt"'
assert_eq       "review: new file in the review tree" "agent" "$(cat "$run_dir/review/review/new.txt" 2>/dev/null)"
assert_eq       "review: guest conflict candidate kept aside" "guest" "$(cat "$run_dir/review/guest-conflicts/untracked.txt" 2>/dev/null)"
assert          "review: new file NOT in the live project" test ! -e "$dr/repo/new.txt"
assert_eq       "review: live edit kept" "old" "$(cat "$dr/repo/sub/keep.txt")"
assert_eq       "review: live tree bytes unchanged" "$before" \
  "$(cd "$dr/repo" && find . -path ./.git -prune -o -type f -print0 | sort -z | xargs -0 sha256sum)"
assert_eq       "review: live Git index unchanged" "$git_before" "$(ps_git "$dr/repo" status --porcelain=v1; ps_git "$dr/repo" diff --cached)"
assert_contains "list: shows the review status" "$(ps_silo "$dr/repo" list)" "reviewed: 3 proposed, 1 conflicts"
hint="${out##*Export a patch with: }"
assert_eq       "review: suggested patch path is outside the workspace" "silo snapshot diff $run_id > $run_dir/agent.patch" "$hint"
(cd "$dr/repo/sub" && ps_env bash -c "PATH=$REPO:\$PATH; $hint" 2>/dev/null); rc=$?
assert_eq       "diff: the command review suggests exits 0" "0" "$rc"
assert_contains "diff: the command review suggests writes the patch" "$(cat "$run_dir/agent.patch" 2>/dev/null)" "+++ b/new.txt"
(cd "$dr/repo/sub" && ps_env bash -c "PATH=$REPO:\$PATH; silo snapshot diff $run_id > ~/agent.patch" 2>/dev/null); rc=$?
assert_eq       "diff: the runbook command exits 0" "0" "$rc"
assert          "diff: the runbook patch applies" ps_git "$dr/repo" apply --check "$ps_host/agent.patch"
(cd "$dr/repo" && ps_env "$REPO/silo" snapshot diff "$run_id" > agent.patch 2>"$ps_root/inside.err"); rc=$?
assert_eq       "diff: output file inside the workspace is refused" "2" "$rc"
assert_contains "diff: inside-workspace refusal names the reason" "$(cat "$ps_root/inside.err")" "the live project changed since the review"
rm -f "$dr/repo/agent.patch"

(cd "$dr/repo" && ps_env "$REPO/silo" snapshot diff "$run_id" > "$ps_root/run.patch" 2>"$ps_root/diff.err"); rc=$?
patch_text="$(cat "$ps_root/run.patch")"
assert_eq       "diff: exit 0" "0" "$rc"
assert_contains "diff: new file in the patch" "$patch_text" "+++ b/new.txt"
assert_contains "diff: edit in the patch" "$patch_text" "+agent edit"
assert_absent   "diff: conflict left out of the patch" "$patch_text" "untracked.txt"
assert_contains "diff: binary change listed, not patched" "$(cat "$ps_root/diff.err")" "binary change not in the patch, copy it from the review tree yourself: blob.bin"
assert_contains "diff: conflict listed" "$(cat "$ps_root/diff.err")" "conflict not in the patch, resolve it by hand: untracked.txt"
assert          "diff: patch applies to the live project" ps_git "$dr/repo" apply --check "$ps_root/run.patch"
assert          "diff: does not apply it" test ! -e "$dr/repo/new.txt"
printf 'late host edit\n' > "$dr/repo/sub/keep.txt"
out="$(ps_silo "$dr/repo" diff "$run_id")"; rc=$?
assert_eq       "diff: host edit after the review exits 2" "2" "$rc"
assert_contains "diff: host edit after the review is refused" "$out" "the live project changed since the review"
assert_absent   "diff: stale review prints no patch" "$out" "diff --git"
printf 'old\n' > "$dr/repo/sub/keep.txt"
assert_contains "review: rerun replaces the earlier review" "$(ps_silo "$dr/repo" review "$run_id")" "review tree: $run_dir/review/review"
assert          "review: no staging directories left behind" test -z "$(find "$run_dir" -maxdepth 1 -name '.review-*')"
report_before="$(cat "$run_dir/review/report.json")"

# an interrupted swap keeps the last published review; a concurrent operation is refused
mv "$run_dir/review" "$run_dir/.review-old"; mkdir -m 700 "$run_dir/.review-new"
ln -s /etc/passwd "$gw/link"
out="$(ps_silo "$dr/repo" review "$run_id")"; rc=$?
assert_eq       "interrupted: refused re-review exits 2" "2" "$rc"
assert_eq       "interrupted: retired review restored, not deleted" "$report_before" "$(cat "$run_dir/review/report.json" 2>/dev/null)"
assert_eq       "interrupted: restored conflict candidates" "guest" "$(cat "$run_dir/review/guest-conflicts/untracked.txt" 2>/dev/null)"
assert          "interrupted: stale staging removed" test -z "$(find "$run_dir" -maxdepth 1 -name '.review-*')"
rm "$gw/link"
mv "$run_dir/review" "$run_dir/.review-old"
(cd "$dr/repo" && ps_env "$REPO/silo" snapshot diff "$run_id" > "$ps_root/recovered.patch" 2>/dev/null); rc=$?
assert_eq       "interrupted: diff restores the review and exports" "0" "$rc"
assert          "interrupted: diff restored review/" test -f "$run_dir/review/report.json"
mkdir -m 700 "$run_dir/.review-new"
ps_locked() { (cd "$dr/repo" && flock "$run_dir" env -u SILOAI_DATA_PROFILE HOME="$ps_host" XDG_STATE_HOME="$ps_state" "$REPO/silo" snapshot "$@" 2>&1); }
out="$(ps_locked review "$run_id")"; rc=$?
assert_eq       "lock: concurrent review exits 2" "2" "$rc"
assert_contains "lock: concurrent review refused" "$out" "is running"
assert          "lock: another review's staging left alone" test -d "$run_dir/.review-new"
assert_contains "lock: concurrent diff refused" "$(ps_locked diff "$run_id")" "is running"
assert_contains "lock: concurrent drop refused" "$(ps_locked drop "$run_id")" "is running"
assert          "lock: drop refused keeps the run" test -f "$run_dir/review/report.json"
rmdir "$run_dir/.review-new"

# guest output that is unsafe refuses the review instead of importing it
ln -s /etc/passwd "$gw/link"
out="$(ps_silo "$dr/repo" review "$run_id")"; rc=$?
assert_eq       "review: guest symlink refused" "2" "$rc"
assert_contains "review: refusal message" "$out" "workspace snapshot refused: workspace rejects links"
assert_eq       "review: refused re-review keeps the previous report" "$report_before" "$(cat "$run_dir/review/report.json" 2>/dev/null)"
assert_eq       "review: refused re-review keeps the conflict candidates" "guest" "$(cat "$run_dir/review/guest-conflicts/untracked.txt" 2>/dev/null)"
assert          "review: refused re-review leaves no staging directory" test -z "$(find "$run_dir" -maxdepth 1 -name '.review-*')"
rm "$gw/link"; printf 'X=1\n' > "$gw/.env.local"
assert_contains "review: guest secret path refused" "$(ps_silo "$dr/repo" review "$run_id")" "guest output contains protected configuration or secret path"
rm "$gw/.env.local"
assert_contains "cli: run id traversal refused" "$(ps_silo "$dr/repo" review ../x)" "is not of the form"
assert_contains "cli: unknown run refused" "$(ps_silo "$dr/repo" review snap-20000101T000000Z-abcdef)" "no snapshot run"
assert_contains "cli: diff needs a review" "$(ps_silo "$dr/repo" diff snap-20000101T000000Z-abcdef)" "no snapshot run"
assert_contains "cli: usage" "$(ps_silo "$dr/repo" apply "$run_id")" "usage: silo snapshot list"
mkdir -m 000 "$gw/locked"
out="$(ps_silo "$dr/repo" drop "$run_id")"; rc=$?
assert_eq       "drop: exit 0 even with a guest-locked directory" "0" "$rc"
assert          "drop: run directory removed" test ! -e "$run_dir"
assert_contains "drop: list is empty again" "$(ps_silo "$dr/repo" list)" "no workspace snapshots for $dr"

# refusals fail the launch with workspace.py's reason and never fall back to the live workspace
ps_refuse() {
  local name="$1" dir="$2" want="$3" out rc
  : > "$ps_calls"
  out="$(SILOAI_VARIANT=snap ps_stub "$dir" claude)"; rc=$?
  assert_eq       "refuse: $name exits 2" "2" "$rc"
  assert_contains "refuse: $name message" "$out" "$want"
  assert_eq       "refuse: $name never starts the runtime" "" "$(cat "$ps_calls")"
}
ps_state_count() { find "$ps_state/siloai/snapshots" -mindepth 2 -maxdepth 2 2>/dev/null | wc -l; }
mg="$ps_root/merge"; ps_tree "$mg" "$ps_snap_yaml"; ps_git "$mg/repo" init -q
printf 'a\n' > "$mg/repo/f"; ps_git "$mg/repo" add f; ps_git "$mg/repo" commit -qm a
ps_git "$mg/repo" checkout -qb other; printf 'b\n' > "$mg/repo/f"; ps_git "$mg/repo" commit -qam b
ps_git "$mg/repo" checkout -q main; printf 'c\n' > "$mg/repo/f"; ps_git "$mg/repo" commit -qam c
ps_git "$mg/repo" merge -q other >/dev/null 2>&1
ps_refuse "unresolved merge" "$mg/repo" "resolve existing index merge conflicts before snapshot"
ns="$ps_root/nested"; ps_tree "$ns" "$ps_snap_yaml"; ps_git "$ns/repo" init -q; ps_git "$ns/repo/sub" init -q
ps_refuse "nested repository" "$ns/repo" "nested Git repositories require explicit exclusion"
ps_tree "$ns" $'version: 1\nvariants:\n  snap: {workspace: snapshot, workspace_exclude: [sub]}'
: > "$ps_calls"
assert_eq "refuse: workspace_exclude admits the nested repository" "0" "$(SILOAI_VARIANT=snap ps_stub "$ns/repo" claude >/dev/null; echo $?)"
assert_absent "refuse: excluded nested repository not copied" "$(find "$ps_state/siloai/snapshots" -path '*/workspace/sub')" "sub"
sl="$ps_root/symlink"; ps_tree "$sl" "$ps_snap_yaml"; ps_git "$sl/repo" init -q; ln -s /etc/hostname "$sl/repo/link"
count="$(ps_state_count)"
ps_refuse "symlink in the workspace" "$sl/repo" "workspace rejects links, sockets, pipes and devices"
assert_eq "refuse: no partial snapshot left behind" "$count" "$(ps_state_count)"
in_tree="$ps_root/intree"; ps_tree "$in_tree" "$ps_snap_yaml"; ps_git "$in_tree/repo" init -q
: > "$ps_calls"
out="$(cd "$in_tree/repo" && SILOAI_VARIANT=snap PATH="$ps_fake:$PATH" env -u SILOAI_DATA_PROFILE HOME="$ps_host" \
  XDG_STATE_HOME="$in_tree/.silo/state" "$REPO/run.sh" claude 2>&1)"; rc=$?
assert_eq       "refuse: state root inside the tree exits 2" "2" "$rc"
assert_contains "refuse: state root inside the tree message" "$out" "set XDG_STATE_HOME outside the project tree"
assert          "refuse: state root inside the tree creates nothing" test ! -e "$in_tree/.silo/state"
assert_eq       "refuse: state root inside the tree never starts the runtime" "" "$(cat "$ps_calls")"

# the printed export command survives a state path with spaces
sp="$ps_root/spaces"; ps_tree "$sp" "$ps_snap_yaml"; ps_project "$sp"
ps_xdg="$ps_root/state with spaces"; mkdir -p "$ps_xdg"
sp_run="$(SILOAI_VARIANT=snap ps_stub "$sp/repo" claude | sed -n 's/.*workspace snapshot \([^;]*\);.*/\1/p')"
sp_dir="$ps_xdg/siloai/snapshots/$(printf '%s' "$sp" | sha256sum | cut -c1-16)/$sp_run"
printf 'agent\n' > "$sp_dir/snapshot/workspace/new.txt"
out="$(ps_silo "$sp/repo" review "$sp_run")"
hint="${out##*Export a patch with: }"
assert_contains "spaces: printed patch path is quoted" "$hint" "> '$sp_dir/agent.patch'"
(cd "$sp/repo/sub" && ps_env bash -c "PATH=$REPO:\$PATH; $hint" 2>/dev/null); rc=$?
assert_eq       "spaces: the printed command exits 0" "0" "$rc"
assert          "spaces: the printed command's patch applies" ps_git "$sp/repo" apply "$sp_dir/agent.patch"
assert_eq       "spaces: applied patch adds the agent's file" "agent" "$(cat "$sp/repo/new.txt" 2>/dev/null)"
unset ps_xdg

rc_tree="$ps_root/race"; ps_tree "$rc_tree" "$ps_snap_yaml"; ps_project "$rc_tree"
rc_key="$(printf '%s' "$rc_tree" | sha256sum | cut -c1-16)"
rid="$(SILOAI_VARIANT=snap ps_stub "$rc_tree/repo" claude | sed -n 's/.*workspace snapshot \([^;]*\);.*/\1/p')"
dir="$ps_state/siloai/snapshots/$rc_key/$rid"
(
  exec 9<"$dir"
  flock -x 9 || exit
  for action in review drop; do
    out="$(ps_silo "$rc_tree/repo" "$action" "$rid")"; rc=$?
    printf '%s|%s\n' "$rc" "$out"
  done
) > "$ps_root/race.out"
assert_eq "snapshot review and drop both refuse a locked run" "2" "$(grep -c '^2|.*is running' "$ps_root/race.out")"
assert "snapshot lock protects the run" test -f "$dir/run.json"
assert "snapshot drops after lock release" ps_silo "$rc_tree/repo" drop "$rid"

# live: the agent container sees the snapshot at the workspace path and nothing else of the tree
ps_image="$(SILOAI_LAYER=base siloai_image 2>/dev/null)"
if [ "${SILOAI_SNAPSHOT_OFFLINE:-}" = 1 ]; then
  skip "live: snapshot workspace isolation" "offline subset in quick; run bash test/42-project-snapshot.sh"
elif ! have_cmd podman; then
  skip "live: snapshot workspace isolation" "podman not installed"
elif ! have_image "$ps_image"; then
  skip "live: snapshot workspace isolation" "image $ps_image not built"
else
  lv="$ps_root/live"; ps_tree "$lv" $'version: 1\nvariants:\n  snap: {workspace: snapshot, home: none}'; ps_project "$lv"
  probe='pwd; cat ../tracked.txt; test -e ../.git && echo git || echo no-git; test -e ../.env && echo env || echo no-env
test -e "$1/.silo" && echo silo || echo no-silo; test -e "$2" && echo state || echo no-state
echo from-agent > ../agent.txt && echo wrote'
  # Real HOME here: rootless podman finds its image store through it; project mode mounts nothing from it.
  out="$(cd "$lv/repo/sub" && env -u SILOAI_DATA_PROFILE XDG_STATE_HOME="$ps_state" SILOAI_VARIANT=snap SILOAI_IMAGE="$ps_image" \
    "$REPO/run.sh" bash -c "$probe" probe "$lv" "$ps_state" </dev/null 2>/dev/null)"
  assert_eq "live: container sees the snapshot at the workspace path only" \
    "$lv/repo/sub"$'\nstaged\nunstaged\nno-git\nno-env\nno-silo\nno-state\nwrote' "$out"
  assert "live: agent's file not in the live project" test ! -e "$lv/repo/agent.txt"
  lv_run="$(cd "$lv/repo" && ps_env "$REPO/silo" snapshot list 2>/dev/null | sed -n 's/^  \(snap-[^ ]*\) .*/\1/p')"
  ps_silo "$lv/repo" review "$lv_run" >/dev/null
  assert_contains "live: agent's file in the review report" \
    "$(cat "$ps_state/siloai/snapshots/$(printf '%s' "$lv" | sha256sum | cut -c1-16)/$lv_run/review/report.json" 2>/dev/null)" '"path": "agent.txt"'
  assert "live: agent's file still not in the live project after review" test ! -e "$lv/repo/agent.txt"
fi

if [ "$ps_test_standalone" = 1 ]; then
  t_summary
  exit $?
fi
