#!/usr/bin/env bash
# 35-project-home.sh — project-tree silo home (adr-009): discovery, silo.yaml v1, overlap
# refusals, git-root resolution, ancestor overlay + deny-list, dry-run plan, live persistence.
# Standalone: bash test/35-project-home.sh   (also sourced by test.sh quick)

project_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  project_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

pj_root="$(mktemp -d)"; T_TMP+=("$pj_root")
pj_root="$(cd "$pj_root" && pwd -P)"
pj_home="$pj_root/host-home"; mkdir -p "$pj_home"

# pj_tree <dir> <silo.yaml body> — create a fixture tree with owner config (mode 0600)
pj_tree() {
  mkdir -p "$1/.silo"
  printf '%s\n' "$2" > "$1/.silo/silo.yaml"
  chmod 600 "$1/.silo/silo.yaml"
}
# pj_run <dir> <run.sh args...> — run.sh from <dir> with auto-discovery and a fake host home
pj_run() {
  local dir="$1"; shift
  (cd "$dir" && env -u SILOAI_DATA_PROFILE HOME="$pj_home" "$REPO/run.sh" "$@" 2>&1)
}
pj_dry() { local dir="$1"; shift; SILOAI_DRYRUN=1 pj_run "$dir" "$@"; }
pj_py() { "$REPO/dist/silo-core" project_home "$@"; }

# discovery
pj_tree "$pj_root/t1" 'version: 1
workspace: cwd'
mkdir -p "$pj_root/t1/app/deep"
assert_eq "discover: nearest tree from a nested dir" "$pj_root/t1" "$(pj_py find --start "$pj_root/t1/app/deep")"
pj_py find --start "$pj_home" >/dev/null 2>&1; assert_eq "discover: no tree -> exit 1" "1" "$?"
pj_tree "$pj_root/t1/app/inner" 'version: 1
workspace: cwd'
assert_eq "discover: deeper tree wins" "$pj_root/t1/app/inner" "$(pj_py find --start "$pj_root/t1/app/inner")"
rm -rf "$pj_root/t1/app/inner"

# dry-run plan contents
dry="$(pj_dry "$pj_root/t1/app" claude)"; dry_rc=$?
assert_eq       "dryrun: exit 0" "0" "$dry_rc"
assert_contains "dryrun: home mounted at /home/dev" "$dry" "-v $pj_root/t1/.silo-home:/home/dev "
assert_contains "dryrun: workspace at its host path" "$dry" "-v $pj_root/t1/app:$pj_root/t1/app "
assert_contains "dryrun: workdir is the launch dir" "$dry" "-w $pj_root/t1/app "
assert_contains "dryrun: XDG inside /home/dev" "$dry" "XDG_STATE_HOME=/home/dev/.local/state"
assert_contains "dryrun: podman keep-id" "$dry" "--userns=keep-id"
assert_absent   "dryrun: no host-home sub-mounts" "$dry" ":/home/dev/"
assert_absent   "dryrun: no host home path" "$dry" "$pj_home"
assert_absent   "dryrun: .silo never mounted" "$dry" "/.silo:"
assert_absent   "dryrun: no persistent session" "$dry" "run -d"
assert_contains "dryrun: reports home creation" "$dry" "would create $pj_root/t1/.silo-home"
assert "dryrun: home not created" test ! -e "$pj_root/t1/.silo-home"
assert_absent   "dryrun: no SILOAI_ENV passthrough" \
  "$(cd "$pj_root/t1/app" && SILOAI_DRYRUN=1 SILOAI_ENV=PJ_SECRET PJ_SECRET=v ANTHROPIC_API_KEY=k env -u SILOAI_DATA_PROFILE HOME="$pj_home" "$REPO/run.sh" claude 2>&1)" " -e PJ_SECRET"
pj_tree "$pj_root/t1" 'version: 1
workspace: cwd
image: example/project:1'
assert_contains "dryrun: silo.yaml image used" "$(pj_dry "$pj_root/t1/app" claude)" " example/project:1 claude"
assert_contains "dryrun: SILOAI_IMAGE beats silo.yaml image" "$(SILOAI_IMAGE=env:2 pj_dry "$pj_root/t1/app" claude)" " env:2 claude"
pj_tree "$pj_root/t1" 'version: 1
workspace: cwd
image: example/project:1'
img="$(SILOAI_DISTRO=alpine pj_dry "$pj_root/t1/app" claude)"; img_rc=$?
assert_eq       "image: silo.yaml image skips a failing host resolution" "0" "$img_rc"
assert_contains "image: silo.yaml image used despite bad distro" "$img" " example/project:1 claude"
pj_tree "$pj_root/t1" 'version: 1
workspace: cwd'
SILOAI_DISTRO=alpine pj_dry "$pj_root/t1/app" claude >/dev/null; img_rc=$?
assert_eq "image: no silo.yaml image -> host resolution still fails" "2" "$img_rc"
assert_contains "profile: SILOAI_DATA_PROFILE=legacy forces legacy" \
  "$(cd "$pj_root/t1/app" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=legacy HOME="$pj_home" "$REPO/run.sh" claude 2>&1)" "-v $pj_root/t1/app:$pj_root/t1/app"
assert_absent "profile: legacy ignores the project home" \
  "$(cd "$pj_root/t1/app" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=legacy HOME="$pj_home" "$REPO/run.sh" claude 2>&1)" ".silo-home"
assert_contains "profile: scoped forced -> scoped state, not project home" \
  "$(cd "$pj_root/t1/app" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=scoped HOME="$pj_home" "$REPO/run.sh" claude 2>&1)" "siloai/scopes/"
# ticket-138: outside a project tree the default is scoped (no ambient host credentials); legacy is opt-in
pj_out="$(mktemp -d)"; T_TMP+=("$pj_out"); mkdir -p "$pj_home/.ssh"
pj_nt="$(cd "$pj_out" && SILOAI_DRYRUN=1 GH_TOKEN=synthetic-138 env -u SILOAI_DATA_PROFILE HOME="$pj_home" "$REPO/run.sh" claude 2>&1)"
assert_contains "profile: no tree and no setting -> scoped state" "$pj_nt" "siloai/scopes/"
assert_absent   "profile: the scoped default mounts no host ~/.ssh" "$pj_nt" "$pj_home/.ssh:"
assert_absent   "profile: the scoped default forwards no GH_TOKEN" "$pj_nt" "-e GH_TOKEN"
pj_cfg="$(mktemp)"; T_TMP+=("$pj_cfg"); printf '[defaults]\ndata_profile = "legacy"\n' > "$pj_cfg"
pj_lg="$(cd "$pj_out" && SILOAI_DRYRUN=1 GH_TOKEN=synthetic-138 SILOAI_CONFIG="$pj_cfg" env -u SILOAI_DATA_PROFILE HOME="$pj_home" "$REPO/run.sh" claude 2>&1)"
assert_absent   "profile: config data_profile=legacy still opts in" "$pj_lg" "siloai/scopes/"
assert_contains "profile: the legacy opt-in mounts the host ~/.ssh" "$pj_lg" "$pj_home/.ssh:"
assert_contains "profile: SILOAI_DATA_PROFILE=legacy still opts in" \
  "$(cd "$pj_out" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=legacy HOME="$pj_home" "$REPO/run.sh" claude 2>&1)" "$pj_home/.ssh:"
pj_iso="$(cd "$pj_out" && SILOAI_DRYRUN=1 GH_TOKEN=synthetic-138 env -u SILOAI_DATA_PROFILE HOME="$pj_home" "$REPO/run.sh" --isolated claude 2>&1)"; pj_rc=$?
assert_eq       "profile: no tree, the isolated tier still launches with the scoped default" "0" "$pj_rc"
assert_absent   "profile: no tree, the isolated tier gets no host state" "$pj_iso" "$pj_home"
rm -rf "$pj_home/.ssh"
vm_out="$(cd "$pj_root/t1/app" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE HOME="$pj_home" "$REPO/silo-vm.sh" claude 2>&1)"; vm_rc=$?
assert_eq       "vm: project mode launches (ticket-129)" "0" "$vm_rc"
assert_contains "vm: project tree, home and workspace resolved" "$vm_out" \
  "silo-vm: project: tree=$pj_root/t1 home=$pj_root/t1/.silo-home workspace=$pj_root/t1/app workdir=$pj_root/t1/app"
assert_absent   "vm: project mode never uses the scoped state store" "$vm_out" "data=scoped"
mk_cfg <<'EOF'
[podman]
args = "--memory=1g"
[agent.claude]
podman_args = "--cpus=1"
EOF
raw_out="$(pj_dry "$pj_root/t1/app" claude)"; raw_rc=$?
assert_eq       "raw podman args: project launch still runs" "0" "$raw_rc"
assert_contains "raw podman args: warning names both settings" "$raw_out" "ignoring [podman].args [agent.claude].podman_args"
assert_absent   "raw podman args: global args not in argv" "$raw_out" "--memory=1g"
assert_absent   "raw podman args: per-agent args not in argv" "$raw_out" "--cpus=1"
assert_eq       "raw podman args: one warning line" "1" "$(printf '%s\n' "$raw_out" | grep -c 'ignoring \[podman\]')"
# ticket-142: the note is printed only in a dry run or with SILOAI_VERBOSE=1, not on every launch
assert_eq       "raw podman args: no note on a real launch" "" "$(bash -c '. "$1/lib/common.sh"; HERE="$1"; . "$1/lib/data-policy.sh"; unset SILOAI_DRYRUN SILOAI_VERBOSE; siloai_raw_args_notice note' x "$REPO" 2>&1)"
assert_eq       "raw podman args: the note with SILOAI_VERBOSE=1" "note" "$(bash -c '. "$1/lib/common.sh"; HERE="$1"; . "$1/lib/data-policy.sh"; unset SILOAI_DRYRUN; SILOAI_VERBOSE=1 siloai_raw_args_notice note' x "$REPO" 2>&1)"
# ticket-138: outside a tree the scoped default drops the raw args instead of refusing the launch
pj_noraw="$(mktemp -d)"; T_TMP+=("$pj_noraw")
raw_sc="$(cd "$pj_noraw" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE HOME="$pj_home" "$REPO/run.sh" claude 2>&1)"; raw_rc=$?
assert_eq       "raw podman args: the scoped default still launches" "0" "$raw_rc"
assert_contains "raw podman args: the scoped default names what it ignores" "$raw_sc" "siloai: scoped: ignoring [podman].args [agent.claude].podman_args"
assert_absent   "raw podman args: the scoped default drops them" "$raw_sc" "--memory=1g"
assert_contains "raw podman args: an explicit legacy profile keeps them" \
  "$(cd "$pj_noraw" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=legacy HOME="$pj_home" "$REPO/run.sh" claude 2>&1)" "--memory=1g"
assert_contains "raw podman args: scoped mode still refuses" \
  "$(cd "$pj_root/t1/app" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=scoped HOME="$pj_home" "$REPO/run.sh" claude 2>&1)" \
  "raw runtime arguments are unsupported with scoped data"
clr_cfg

# host config as a Stow link: followed once when the target is owner-only and outside the workspace
mkdir -p "$pj_root/dotfiles/siloai" "$pj_root/linkcfg"
printf '[defaults]\n' > "$pj_root/dotfiles/siloai/config.toml"; chmod 644 "$pj_root/dotfiles/siloai/config.toml"
ln -s ../dotfiles/siloai/config.toml "$pj_root/linkcfg/config.toml"
link_out="$(SILOAI_CONFIG="$pj_root/linkcfg/config.toml" pj_dry "$pj_root/t1/app" claude)"; link_rc=$?
assert_eq       "linked host config: accepted" "0" "$link_rc"
assert_contains "linked host config: plan printed" "$link_out" "-v $pj_root/t1/.silo-home:/home/dev "
chmod 664 "$pj_root/dotfiles/siloai/config.toml"
assert_contains "linked host config: group-writable target refused" \
  "$(SILOAI_CONFIG="$pj_root/linkcfg/config.toml" pj_dry "$pj_root/t1/app" claude)" "not group/world writable"
chmod 644 "$pj_root/dotfiles/siloai/config.toml"
printf '[defaults]\n' > "$pj_root/t1/app/inside.toml"; chmod 600 "$pj_root/t1/app/inside.toml"
ln -sfn "$pj_root/t1/app/inside.toml" "$pj_root/linkcfg/config.toml"
assert_contains "linked host config: target inside the workspace refused" \
  "$(SILOAI_CONFIG="$pj_root/linkcfg/config.toml" pj_dry "$pj_root/t1/app" claude)" "outside writable project"
ln -s "$pj_root/dotfiles/siloai/config.toml" "$pj_root/t1/app/link.toml"
assert_contains "linked host config: link inside the workspace refused" \
  "$(SILOAI_CONFIG="$pj_root/t1/app/link.toml" pj_dry "$pj_root/t1/app" claude)" "outside writable project"
rm -f "$pj_root/t1/app/inside.toml" "$pj_root/t1/app/link.toml"

# schema validation
pj_schema() {
  local name="$1" body="$2" want="$3" out rc
  pj_tree "$pj_root/schema" "$body"; mkdir -p "$pj_root/schema/w"
  out="$(pj_dry "$pj_root/schema/w" claude)"; rc=$?
  assert_eq "schema: $name exits 2" "2" "$rc"
  assert_contains "schema: $name message" "$out" "$want"
}
pj_schema "unknown key"        $'version: 1\nworkspace: cwd\nfoo: 1'     "unknown key(s): foo"
pj_schema "missing version"    'workspace: cwd'                           "version must be 1"
pj_schema "version 2"          $'version: 2\nworkspace: cwd'             "version must be 1"
pj_schema "bad home_mode"      $'version: 1\nworkspace: cwd\nhome_mode: private' "home_mode must be shared or per-agent"
pj_schema "variants as a list" $'version: 1\nworkspace: cwd\nvariants: [a]' "variants must be a mapping of variant name to settings"
pj_schema "bad workspace"      $'version: 1\nworkspace: home'            "workspace must be git-root or cwd"
pj_schema "bad image"          $'version: 1\nworkspace: cwd\nimage: "--privileged"' "image must be a container image reference"
pj_schema "duplicate key"      $'version: 1\nworkspace: cwd\nworkspace: cwd' "duplicate key"
pj_schema "not a mapping"      '- version'                                "must be a mapping"
pj_schema "invalid YAML"       'version: [1'                              "invalid YAML"
# adr-012 (ticket-147): the Nix keys are refused with a pointer, top level and per variant
pj_schema "removed nix key"    $'version: 1\nworkspace: cwd\nnix: off'   "nix: in-container Nix devShells were removed (adr-012)"
pj_schema "removed nix_cache"  $'version: 1\nworkspace: cwd\nnix_cache: on' "nix_cache: in-container Nix devShells were removed"
pj_schema "removed variant nix_source" $'version: 1\nworkspace: cwd\nvariants:\n  f: {nix_source: flake}' \
  "variants.f: nix_source: in-container Nix devShells were removed"
out="$(cd "$pj_root/schema/w" && "$REPO/silo" nix prewarm 2>&1)"; rc=$?
assert_eq       "silo nix: removed subcommand exits 2" "2" "$rc"
assert_contains "silo nix: names adr-012" "$out" "removed with in-container Nix (adr-012)"
pj_tree "$pj_root/schema" $'version: 1\nworkspace: cwd\nvariants: []\nhome_mode: shared'
assert_eq "schema: empty variants + shared accepted" "0" "$(pj_dry "$pj_root/schema/w" claude >/dev/null; echo $?)"
chmod 664 "$pj_root/schema/.silo/silo.yaml"
assert_contains "schema: group-writable silo.yaml refused" "$(pj_dry "$pj_root/schema/w" claude)" "chmod go-w"
# ticket-166: plan checks the policy file's owner and mode before it parses silo.yaml or runs git
for pj_body in 'version: [1' $'version: 1\nworkspace: git-root'; do
  pj_tree "$pj_root/order" "$pj_body"; mkdir -p "$pj_root/order/w"; chmod 664 "$pj_root/order/.silo/silo.yaml"
  out="$(pj_py plan --start "$pj_root/order/w" --home "$pj_home" 2>&1)"
  assert_contains "policy order: unsafe silo.yaml refused before parsing (${pj_body//$'\n'/ })" "$out" "group/world writable"
  assert_absent   "policy order: no parse or git error (${pj_body//$'\n'/ })" "$out" "invalid YAML"
  assert_absent   "policy order: no git_root error (${pj_body//$'\n'/ })" "$out" "not inside a Git repository"
done
pj_tree "$pj_root/order" 'version: [1'
assert_contains "policy order: a safe file still reaches the parser" "$(pj_py plan --start "$pj_root/order/w" --home "$pj_home" 2>&1)" "invalid YAML"

# overlap refusals
pj_tree "$pj_root/t2" 'version: 1
workspace: cwd'
pj_refuse() {
  local name="$1" dir="$2" want="$3" out rc
  out="$(pj_dry "$dir" claude)"; rc=$?
  assert_eq "refuse: $name exits 2" "2" "$rc"
  assert_contains "refuse: $name message" "$out" "$want"
}
pj_refuse "workspace is the tree (contains .silo)" "$pj_root/t2" "contains $pj_root/t2/.silo"
mkdir -p "$pj_root/t2/.silo-home/sub" "$pj_root/t2/.silo/sub"
pj_refuse "workspace inside .silo-home" "$pj_root/t2/.silo-home/sub" "is inside $pj_root/t2/.silo-home"
pj_refuse "workspace inside .silo"      "$pj_root/t2/.silo/sub"      "is inside $pj_root/t2/.silo"
pj_tree "$pj_root/t3" 'version: 1'
mkdir -p "$pj_root/t3/repo/.silo-home"
git -C "$pj_root/t3/repo" init -q
pj_tree "$pj_root/t3/repo" 'version: 1'
pj_refuse "git-root workspace contains .silo-home" "$pj_root/t3/repo" "contains $pj_root/t3/repo/.silo"
pj_tree "$pj_home/proj" 'version: 1
workspace: cwd'
mkdir -p "$pj_home/proj/w"
assert_eq "refuse: none for a project under the host home" "0" "$(pj_dry "$pj_home/proj/w" claude >/dev/null; echo $?)"
for private in .ssh .config/gh .aws; do
  pj_tree "$pj_home/$private/tree" 'version: 1
workspace: cwd'
  mkdir -p "$pj_home/$private/tree/w"
  pj_refuse "workspace inside host $private" "$pj_home/$private/tree/w" "inside the private host directory $pj_home/${private%%/*}"
done
pj_tree "$pj_root/t4" 'version: 1
workspace: cwd'
mkdir -p "$pj_root/t4/w"; ln -s "$pj_root/elsewhere" "$pj_root/t4/.silo-home"
pj_refuse "symlinked .silo-home" "$pj_root/t4/w" "must be real directories"

# git-root: superproject-aware
if have_cmd git; then
  pj_git() { git -c user.name=t -c user.email=t@example.invalid -c protocol.file.allow=always "$@" >/dev/null 2>&1; }
  pj_tree "$pj_root/t5" 'version: 1'
  git init -q "$pj_root/sub-src"; pj_git -C "$pj_root/sub-src" commit -q --allow-empty -m init
  git init -q "$pj_root/t5/super"; pj_git -C "$pj_root/t5/super" commit -q --allow-empty -m init
  pj_git -C "$pj_root/t5/super" submodule add "$pj_root/sub-src" src/sub
  mkdir -p "$pj_root/t5/super/src/sub/pkg"
  if [ -d "$pj_root/t5/super/src/sub/.git" ] || [ -f "$pj_root/t5/super/src/sub/.git" ]; then
    sm="$(pj_dry "$pj_root/t5/super/src/sub/pkg" claude)"
    assert_contains "git-root: submodule resolves to superproject" "$sm" "-v $pj_root/t5/super:$pj_root/t5/super "
    assert_contains "git-root: workdir stays in the submodule" "$sm" "-w $pj_root/t5/super/src/sub/pkg "
    assert_contains "git-root: plain repo root" "$(pj_dry "$pj_root/t5/super" claude)" "-v $pj_root/t5/super:$pj_root/t5/super "
  else
    fail "git-root: submodule fixture" "git submodule add failed"
  fi
  mkdir -p "$pj_root/t5/nogit"
  assert_contains "git-root: outside Git is refused" "$(pj_dry "$pj_root/t5/nogit" claude)" "not inside a Git repository"
else
  skip "git-root: superproject resolution" "git not installed"
fi

# ancestor overlay + deny-list
ov="$pj_root/ov"; mkdir -p "$ov/mid/.silo-home"
pj_tree "$ov/mid/tree" 'version: 1
workspace: cwd'
mkdir -p "$ov/.silo-home" "$ov/mid/tree/w" "$ov/mid/tree/.silo-home/.claude"
chmod 700 "$ov/.silo-home" "$ov/mid/.silo-home" "$ov/mid/tree/.silo-home"
pj_put() { mkdir -p "$(dirname "$1")"; printf '%s' "$2" > "$1"; }
pj_put "$ov/.silo-home/.config/tool/config.yaml" far
pj_put "$ov/.silo-home/.claude/settings.json" far
pj_put "$ov/mid/.silo-home/.claude/settings.json" near
pj_put "$ov/mid/.silo-home/.claude/CLAUDE.md" near
pj_put "$ov/mid/tree/.silo-home/.claude/CLAUDE.md" own
for rel in .claude/.credentials.json .claude.json .codex/auth.json .pi/agent/auth.json .pi/agent/mcp-auth.json .vibe/.env \
           .pi/agent/sessions/s1.jsonl .config/gh/hosts.yml .config/llm/keys.json .local/share/keyrings/login.keyring \
           .local/state/x .cache/x .gemini/oauth_creds.json .config/tool/history.db .config/tool/history.db-wal \
           .config/tool/history.db-shm .ssh/id_ed25519 .gemini/antigravity-cli/antigravity-oauth-token \
           .config/antigravity/plugin-secrets.json .config/antigravity/credential-user-scope \
           .claude/backups/.claude.json.backup.1 .npm/_cacache/index-v5/x .npm/_logs/debug.log .codex/tmp/x \
           .codex/log/codex.log .codex/packages/codex-bin; do
  pj_put "$ov/mid/.silo-home/$rel" ancestor-secret
done
pj_put "$ov/mid/tree/.silo-home/.codex/auth.json" own-login
ln -s /etc/hostname "$ov/mid/.silo-home/.config/linked"
dro="$(pj_dry "$ov/mid/tree/w" claude)"
assert_contains "overlay: dry-run lists the copy" "$dro" "would copy: $ov/mid/.silo-home/.claude/settings.json"
assert "overlay: dry-run copies nothing" test ! -e "$ov/mid/tree/.silo-home/.claude/settings.json"
for rel in .claude/backups .npm/_cacache .npm/_logs .codex/tmp .codex/log .codex/packages; do
  assert_contains "overlay: dry-run reports the deny-listed $rel" "$dro" "deny-listed, not copied: $ov/mid/.silo-home/$rel ->"
done
assert_absent "overlay: launch does not repeat deny-listed directories" \
  "$(pj_py prepare --tree "$ov/mid/tree" 2>&1)" "deny-listed, not copied: $ov/mid/.silo-home/.claude/backups ->"
rm -rf "$ov/mid/tree/.silo-home/.config/tool" "$ov/mid/tree/.silo-home/.claude/settings.json"
ovq="$(env -u SILOAI_VERBOSE "$REPO/dist/silo-core" project_home prepare --tree "$ov/mid/tree" 2>&1)"
# ticket-142: a launch prints one overlay summary, not a line per file; SILOAI_VERBOSE=1 lists them
assert_contains "overlay quiet: one summary line for the copies" "$ovq" "siloai: project: overlay: copied "
assert_absent   "overlay quiet: no per-file copy lines" "$ovq" "overlay copied:"
assert_absent   "overlay quiet: no deny-list lines" "$ovq" "deny-listed"
rm -f "$ov/mid/tree/.silo-home/.claude/settings.json"
ovv="$(SILOAI_VERBOSE=1 "$REPO/dist/silo-core" project_home prepare --tree "$ov/mid/tree" 2>&1)"
assert_contains "overlay verbose: SILOAI_VERBOSE=1 lists each copy" "$ovv" "overlay copied: $ov/mid/.silo-home/.claude/settings.json"
assert_absent   "overlay: a launch with nothing to copy prints nothing" "$(env -u SILOAI_VERBOSE "$REPO/dist/silo-core" project_home prepare --tree "$ov/mid/tree" 2>&1)" "overlay"
assert_eq "overlay: config file copied from ancestor" "far" "$(cat "$ov/mid/tree/.silo-home/.config/tool/config.yaml" 2>/dev/null)"
assert_eq "overlay: nearer ancestor wins" "near" "$(cat "$ov/mid/tree/.silo-home/.claude/settings.json" 2>/dev/null)"
assert_eq "overlay: nearest home's own file kept" "own" "$(cat "$ov/mid/tree/.silo-home/.claude/CLAUDE.md")"
assert_eq "overlay: deny-listed existing file never overwritten" "own-login" "$(cat "$ov/mid/tree/.silo-home/.codex/auth.json")"
created=""
for rel in .claude/.credentials.json .claude.json .pi/agent/auth.json .pi/agent/mcp-auth.json .vibe/.env \
           .pi/agent/sessions/s1.jsonl .config/gh/hosts.yml .config/llm/keys.json .local/share/keyrings/login.keyring \
           .local/state/x .cache/x .gemini/oauth_creds.json .config/tool/history.db .config/tool/history.db-wal \
           .config/tool/history.db-shm .ssh/id_ed25519 .gemini/antigravity-cli/antigravity-oauth-token \
           .config/antigravity/plugin-secrets.json .config/antigravity/credential-user-scope \
           .claude/backups/.claude.json.backup.1 .npm/_cacache/index-v5/x .npm/_logs/debug.log .codex/tmp/x \
           .codex/log/codex.log .codex/packages/codex-bin; do
  [ -e "$ov/mid/tree/.silo-home/$rel" ] && created="$created $rel"
done
assert_eq "overlay: no deny-listed path created" "" "$created"
assert "overlay: symlinks not copied" test ! -e "$ov/mid/tree/.silo-home/.config/linked"
assert_absent "overlay: deny-list secret absent from home" "$(grep -rl ancestor-secret "$ov/mid/tree/.silo-home" 2>/dev/null)" "ancestor-secret"
assert_eq "overlay: copied file is host-UID owned" "$(id -u)" "$(stat -c %u "$ov/mid/tree/.silo-home/.config/tool/config.yaml" 2>/dev/null)"
assert "codex: file credential store configured" grep -qx 'cli_auth_credentials_store = "file"' "$ov/mid/tree/.silo-home/.codex/config.toml"
pj_put "$ov/mid/tree/.silo-home/.codex/config.toml" $'cli_auth_credentials_store = "keyring"\nmodel = "x"\n[tui]\n'
pj_py prepare --tree "$ov/mid/tree" >/dev/null 2>&1
assert_eq "codex: existing user setting not clobbered" "1" "$(grep -c cli_auth_credentials_store "$ov/mid/tree/.silo-home/.codex/config.toml")"
pj_put "$ov/mid/tree/.silo-home/.codex/config.toml" $'"cli_auth_credentials_store" = "keyring"\n'
pj_py prepare --tree "$ov/mid/tree" >/dev/null 2>&1
assert_eq "codex: quoted root key respected" $'"cli_auth_credentials_store" = "keyring"' "$(cat "$ov/mid/tree/.silo-home/.codex/config.toml")"
pj_put "$ov/mid/tree/.silo-home/.codex/config.toml" $'model = "x"\n[profiles.p]\ncli_auth_credentials_store = "keyring"\n'
pj_py prepare --tree "$ov/mid/tree" >/dev/null 2>&1
assert_eq "codex: nested key does not count as the root setting" "file" \
  "$(python3 -c 'import sys,tomllib;print(tomllib.load(open(sys.argv[1],"rb"))["cli_auth_credentials_store"])' "$ov/mid/tree/.silo-home/.codex/config.toml" 2>&1)"
pj_put "$ov/mid/tree/.silo-home/.codex/config.toml" $'model = \n'
assert_contains "codex: invalid TOML warned" "$(pj_py prepare --tree "$ov/mid/tree" 2>&1)" "not valid TOML"
assert_eq "codex: invalid TOML left unchanged" "model = " "$(cat "$ov/mid/tree/.silo-home/.codex/config.toml")"
pj_put "$ov/mid/tree/.silo-home/.codex/config.toml" $'model = "x"\n'
pj_py prepare --tree "$ov/mid/tree" >/dev/null 2>&1
assert_eq "codex: store prepended, user keys kept" $'cli_auth_credentials_store = "file"\nmodel = "x"' "$(cat "$ov/mid/tree/.silo-home/.codex/config.toml")"

# live: a marker written in one container is visible in a fresh second one, host-UID owned.
# Real HOME here: rootless podman finds its image store through it; project mode mounts nothing from it.
if ! have_cmd podman; then
  skip "live: project home persists across containers" "podman not installed"
elif ! have_image "$(SILOAI_LAYER=base siloai_image 2>/dev/null)"; then
  skip "live: project home persists across containers" "image $(SILOAI_LAYER=base siloai_image 2>/dev/null) not built"
else
  pj_tree "$pj_root/live" 'version: 1
workspace: cwd'
  mkdir -p "$pj_root/live/w"
  (cd "$pj_root/live/w" && env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE SILOAI_LAYER=base \
    "$REPO/run.sh" bash -c 'mkdir -p ~/.claude && echo persisted > ~/.claude/silo-marker' </dev/null >/dev/null 2>&1)
  second="$(cd "$pj_root/live/w" && env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE SILOAI_LAYER=base \
    "$REPO/run.sh" bash -c 'cat ~/.claude/silo-marker' </dev/null 2>/dev/null)"
  assert_eq "live: marker visible in a fresh second container" "persisted" "$second"
  assert_eq "live: marker owned by the host UID" "$(id -u)" "$(stat -c %u "$pj_root/live/.silo-home/.claude/silo-marker" 2>/dev/null)"
fi

if [ "$project_test_standalone" = 1 ]; then
  t_summary
  exit $?
fi
