#!/usr/bin/env bash
# 36-home-sync.sh — `silo home sync` / `silo init` (ticket-091): Stow links copied as regular files,
# approved-root and deny-list refusals, idempotence, manifest-only removal, scaffold safety.
# Standalone: bash test/36-home-sync.sh   (also sourced by test.sh quick)

hs_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  hs_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

hs_root="$(mktemp -d)"; T_TMP+=("$hs_root")
hs_root="$(cd "$hs_root" && pwd -P)"
hs_host="$hs_root/host"
hs_proj="$hs_root/proj"
hs_home="$hs_proj/.silo-home"

hs_silo() { (cd "$hs_proj" && env -u GIT_CONFIG_GLOBAL HOME="$hs_host" "$REPO/silo" "$@" 2>&1); }
hs_sync() { hs_silo home sync "$@"; }

# fixture Stow tree: two dotfiles repos linked into the host home, plus things that must be refused
mkdir -p "$hs_host/dotfiles-common/kak/.config/kak" "$hs_host/dotfiles-prv/kak/.config/kak" \
  "$hs_host/dotfiles-common/bin/.local/bin" "$hs_host/dotfiles-prv/llm/.config/llm" \
  "$hs_host/elsewhere" "$hs_host/.config/kak" "$hs_host/.local/bin" "$hs_host/.config/llm" \
  "$hs_host/.config/gh" "$hs_host/.claude/skills/demo" "$hs_host/.agents/skills/folded"
mkdir -p "$hs_host/dotfiles-common/skills/folded" "$hs_proj"
echo 'colorscheme default' > "$hs_host/dotfiles-common/kak/.config/kak/kakrc"
echo 'local' > "$hs_host/dotfiles-prv/kak/.config/kak/local.kak"
printf '#!/bin/sh\necho ok\n' > "$hs_host/dotfiles-common/bin/.local/bin/validate-agent-output"
chmod 755 "$hs_host/dotfiles-common/bin/.local/bin/validate-agent-output"
echo '{"k":"secret"}' > "$hs_host/dotfiles-prv/llm/.config/llm/keys.json"
echo 'gpt-x' > "$hs_host/dotfiles-prv/llm/.config/llm/default_model.txt"
echo 'oauth_token: x' > "$hs_host/dotfiles-prv/gh-hosts.yml"
echo 'outside' > "$hs_host/elsewhere/rc"
echo 'folded skill' > "$hs_host/dotfiles-common/skills/folded/SKILL.md"
echo 'generated skill' > "$hs_host/.claude/skills/demo/SKILL.md"
ln -s ../../dotfiles-common/kak/.config/kak/kakrc "$hs_host/.config/kak/kakrc"
ln -s ../../dotfiles-prv/kak/.config/kak/local.kak "$hs_host/.config/kak/local.kak"
ln -s ../../elsewhere/rc "$hs_host/.config/kak/outside.kak"
ln -s ../../dotfiles-common/bin/.local/bin/validate-agent-output "$hs_host/.local/bin/validate-agent-output"
ln -s ../../dotfiles-prv/llm/.config/llm/keys.json "$hs_host/.config/llm/keys.json"
ln -s ../../dotfiles-prv/llm/.config/llm/default_model.txt "$hs_host/.config/llm/default_model.txt"
ln -s ../../dotfiles-prv/gh-hosts.yml "$hs_host/.config/gh/hosts.yml"
ln -s ../../../dotfiles-prv/llm/.config/llm/keys.json "$hs_host/.config/kak/innocent.json"
rmdir "$hs_host/.agents/skills/folded"; ln -s ../../dotfiles-common/skills/folded "$hs_host/.agents/skills/folded"
ln -s ../../dotfiles-common/skills/folded "$hs_host/.claude/skills/folded"
mkdir -p "$hs_host/dotfiles-prv/llm/.config/llm/templates/nested"
echo 'prompt: a' > "$hs_host/dotfiles-prv/llm/.config/llm/templates/a.yaml"
echo 'notes' > "$hs_host/dotfiles-prv/llm/.config/llm/templates/notes.md"
echo 'prompt: b' > "$hs_host/dotfiles-prv/llm/.config/llm/templates/nested/b.yaml"
ln -s ../../dotfiles-prv/llm/.config/llm/templates "$hs_host/.config/llm/templates"
echo aliased > "$hs_host/dotfiles-prv/alias-a.kak"; ln "$hs_host/dotfiles-prv/alias-a.kak" "$hs_host/dotfiles-prv/alias.kak"
ln -s ../dotfiles-prv/alias.kak "$hs_host/.config/hardlinked.kak"
printf '[user]\n\tname = Fixture User\n\temail = fixture@example.invalid\n[credential]\n\thelper = store\n[include]\n\tpath = ~/.gitextra\n' > "$hs_host/.gitconfig"
printf '[core]\n\tsshCommand = ssh -i key\n' > "$hs_host/.gitextra"
mkdir -p "$hs_host/dotfiles-prv/agy/.gemini/antigravity-cli" "$hs_host/dotfiles-prv/agy/.config/antigravity" "$hs_host/.gemini"
echo 'host-agy-token' > "$hs_host/dotfiles-prv/agy/.gemini/antigravity-cli/antigravity-oauth-token"
echo '{"host":"agy-plugin-secret"}' > "$hs_host/dotfiles-prv/agy/.config/antigravity/plugin-secrets.json"
echo 'host-agy-scope' > "$hs_host/dotfiles-prv/agy/.config/antigravity/credential-user-scope"
ln -s ../dotfiles-prv/agy/.gemini/antigravity-cli "$hs_host/.gemini/antigravity-cli"
ln -s ../dotfiles-prv/agy/.config/antigravity "$hs_host/.config/antigravity"

# init: scaffold, modes, refusal to overwrite
out="$(cd "$hs_proj" && umask 002 && HOME="$hs_host" "$REPO/silo" init . 2>&1)"; rc=$?
assert_eq       "init: exit 0" "0" "$rc"
assert_contains "init: reports silo.yaml" "$out" "created $hs_proj/.silo/silo.yaml"
assert_eq       "init: silo.yaml mode 0600 under umask 002" "600" "$(stat -c %a "$hs_proj/.silo/silo.yaml")"
assert_eq       "init: .silo mode 0700" "700" "$(stat -c %a "$hs_proj/.silo")"
assert_eq       "init: .silo-home mode 0700" "700" "$(stat -c %a "$hs_home")"
assert_contains "init: scaffold has a snapshot section" "$(cat "$hs_proj/.silo/silo.yaml")" "snapshot:"
assert_absent   "init: scaffold has no absolute home path" "$(cat "$hs_proj/.silo/silo.yaml")" "$hs_host"
assert_contains "init: scaffold selects only top-level llm templates" "$(cat "$hs_proj/.silo/silo.yaml")" "- ~/.config/llm/templates/*.yaml"
assert_absent   "init: scaffold never selects keys.json" "$(cat "$hs_proj/.silo/silo.yaml")" "/keys.json"
hs_presets="$hs_root/presets"
mkdir -p "$hs_presets/.silo" "$hs_presets/repo"
git -C "$hs_presets/repo" init -q
cp "$hs_proj/.silo/silo.yaml" "$hs_presets/.silo/silo.yaml"
assert "init: scaffold passes strict silo.yaml validation" "$REPO/dist/silo-core" project_home plan --start "$hs_presets/repo" --home "$hs_host"
sed -E 's/^  # ((research|build|offline):.*|  .*)$/  \1/' "$hs_proj/.silo/silo.yaml" > "$hs_presets/.silo/silo.yaml"
for hs_variant in research build offline; do
  assert "init: $hs_variant preset passes strict validation" "$REPO/dist/silo-core" project_home plan --start "$hs_presets/repo" --home "$hs_host" --variant "$hs_variant"
done
assert_eq "init: research preset withholds grants" "false:[]" \
  "$("$REPO/dist/silo-core" project_home plan --start "$hs_presets/repo" --home "$hs_host" --variant research | jq -r '"\(.gh):\(.env_names | tojson)"')"
before="$(sha256sum "$hs_proj/.silo/silo.yaml")"
out="$(hs_silo init .)"; rc=$?
assert_eq       "init: second init exits 2" "2" "$rc"
assert_contains "init: refuses to overwrite" "$out" "already exists"
assert_eq       "init: existing silo.yaml untouched" "$before" "$(sha256sum "$hs_proj/.silo/silo.yaml")"
mkdir -p "$hs_root/repo-parent/repo/sub"
git -C "$hs_root/repo-parent/repo" init -q >/dev/null 2>&1
out="$(cd "$hs_root/repo-parent/repo/sub" && HOME="$hs_host" "$REPO/silo" init 2>&1)"
assert_contains "init: default DIR is the git root's parent" "$out" "created $hs_root/repo-parent/.silo/silo.yaml"
assert "init: nothing scaffolded inside the repo" test ! -e "$hs_root/repo-parent/repo/.silo"

cat > "$hs_proj/.silo/silo.yaml" <<'EOF'
version: 1
workspace: cwd
snapshot:
  roots:
    - ~/dotfiles-common
    - $HOME/dotfiles-prv
    - ~/.claude/skills
  paths:
    - ~/.config/kak/
    - ~/.local/bin/validate-agent-output
    - ~/.config/llm/keys.json
    - ~/.config/llm/default_model.txt
    - ~/.config/llm/templates/*.yaml
    - ~/.config/gh/hosts.yml
    - ~/.config/hardlinked.kak
    - ~/.claude/skills/
    - ~/.agents/skills/
    - ~/.claude/.credentials.json
    - ~/.gemini/antigravity-cli/antigravity-oauth-token
    - ~/.config/antigravity/
    - ~/.config/antigravity/plugin-secrets.json
  exclude:
    - ~/.config/kak/*.json
  git_identity: true
EOF
chmod 600 "$hs_proj/.silo/silo.yaml"

# dry run writes nothing
dry="$(hs_sync --dry-run)"; rc=$?
assert_eq       "dry-run: exit 0" "0" "$rc"
assert_contains "dry-run: would add kakrc" "$dry" "would add .config/kak/kakrc"
assert "dry-run: home left empty" test -z "$(ls -A "$hs_home")"
assert "dry-run: no manifest" test ! -e "$hs_proj/.silo/snapshot-manifest.yaml"

# a pre-existing agent login in the home must survive every sync byte-identical
mkdir -p "$hs_home/.claude"; echo '{"token":"agent-login"}' > "$hs_home/.claude/.credentials.json"
mkdir -p "$hs_home/.config/llm"; echo '{"llm":"in-home"}' > "$hs_home/.config/llm/keys.json"
auth_before="$(sha256sum "$hs_home/.claude/.credentials.json" "$hs_home/.config/llm/keys.json")"
mkdir -p "$hs_home/.gemini/antigravity-cli"; echo 'agy-login-in-home' > "$hs_home/.gemini/antigravity-cli/antigravity-oauth-token"

first="$(hs_sync)"; rc=$?
assert_eq       "sync: exit 0" "0" "$rc"
assert_contains "sync: reports added" "$first" "added .config/kak/kakrc"
assert_eq       "sync: dotfiles-common link copied" "colorscheme default" "$(cat "$hs_home/.config/kak/kakrc" 2>/dev/null)"
assert_eq       "sync: dotfiles-prv link copied" "local" "$(cat "$hs_home/.config/kak/local.kak" 2>/dev/null)"
assert_eq       "sync: folded Stow directory followed" "folded skill" "$(cat "$hs_home/.agents/skills/folded/SKILL.md" 2>/dev/null)"
assert_eq       "sync: real file under a generated root copied" "generated skill" "$(cat "$hs_home/.claude/skills/demo/SKILL.md" 2>/dev/null)"
assert_eq       "sync: no symlinks in the home" "" "$(find "$hs_home" -type l)"
assert "sync: copies are regular files" test -f "$hs_home/.local/bin/validate-agent-output" -a ! -L "$hs_home/.local/bin/validate-agent-output"
assert_eq       "sync: executable mode preserved" "755" "$(stat -c %a "$hs_home/.local/bin/validate-agent-output" 2>/dev/null)"
assert_contains "sync: outside-root link refused" "$first" "refused .config/kak/outside.kak (resolves outside the approved snapshot roots)"
assert "sync: outside-root target not written" test ! -e "$hs_home/.config/kak/outside.kak"
assert_contains "sync: listed keys.json refused" "$first" "refused .config/llm/keys.json"
assert_contains "sync: listed gh hosts.yml refused" "$first" "refused .config/gh/hosts.yml"
assert "sync: gh hosts.yml not written" test ! -e "$hs_home/.config/gh/hosts.yml"
assert_contains "sync: listed agent credentials refused" "$first" "refused .claude/.credentials.json"
assert_contains "sync: listed agy token refused" "$first" "refused .gemini/antigravity-cli/antigravity-oauth-token"
assert_contains "sync: listed agy plugin secrets refused" "$first" "refused .config/antigravity/plugin-secrets.json"
assert "sync: no .config/antigravity in the home" test ! -e "$hs_home/.config/antigravity"
assert_eq       "sync: agy login in the home kept" "agy-login-in-home" \
  "$(cat "$hs_home/.gemini/antigravity-cli/antigravity-oauth-token" 2>/dev/null)"
assert_absent   "sync: host agy secrets absent from home" "$(grep -rl -e host-agy -e agy-plugin-secret "$hs_home" 2>/dev/null)" "/"
assert_contains "sync: hard-linked alias refused" "$first" "refused .config/hardlinked.kak (hard-linked"
assert "sync: excluded link to keys.json skipped" test ! -e "$hs_home/.config/kak/innocent.json"
assert_eq       "alias: second destination of a shared directory populated" "folded skill" "$(cat "$hs_home/.claude/skills/folded/SKILL.md" 2>/dev/null)"
assert_eq       "templates: top-level *.yaml copied" "prompt: a" "$(cat "$hs_home/.config/llm/templates/a.yaml" 2>/dev/null)"
assert "templates: non-YAML file not copied" test ! -e "$hs_home/.config/llm/templates/notes.md"
assert "templates: nested directory not copied" test ! -e "$hs_home/.config/llm/templates/nested"
assert_eq       "sync: llm config copied" "gpt-x" "$(cat "$hs_home/.config/llm/default_model.txt" 2>/dev/null)"
assert_eq       "sync: auth files byte-identical after first sync" "$auth_before" \
  "$(sha256sum "$hs_home/.claude/.credentials.json" "$hs_home/.config/llm/keys.json")"
assert_eq       "git identity: only [user] name/email" $'[user]\n\tname = "Fixture User"\n\temail = "fixture@example.invalid"' \
  "$(grep -v '^#' "$hs_home/.gitconfig" 2>/dev/null)"
assert_absent   "git identity: no credential helper or include" "$(cat "$hs_home/.gitconfig" 2>/dev/null)" "helper"
assert_contains "git identity: marked generated" "$first" "added .gitconfig (generated)"
assert_contains "manifest: tracks generated entry" "$(cat "$hs_proj/.silo/snapshot-manifest.yaml" 2>/dev/null)" "kind: generated"
assert_absent   "manifest: no host paths" "$(cat "$hs_proj/.silo/snapshot-manifest.yaml" 2>/dev/null)" "$hs_host"
assert_eq       "manifest: mode 0600" "600" "$(stat -c %a "$hs_proj/.silo/snapshot-manifest.yaml" 2>/dev/null)"
manifest_before="$(sha256sum "$hs_proj/.silo/snapshot-manifest.yaml")"

second="$(hs_sync)"
assert_contains "idempotent: second sync changes nothing" "$second" "0 added, 0 changed, 0 removed"
assert_eq       "idempotent: auth files still byte-identical" "$auth_before" \
  "$(sha256sum "$hs_home/.claude/.credentials.json" "$hs_home/.config/llm/keys.json")"
assert_eq       "idempotent: manifest untouched" "$manifest_before" "$(sha256sum "$hs_proj/.silo/snapshot-manifest.yaml")"

# host change -> changed; agent symlink planted in place of a synced file is replaced, not followed
echo 'colorscheme new' > "$hs_host/dotfiles-common/kak/.config/kak/kakrc"
rm -f "$hs_home/.local/bin/validate-agent-output"; ln -s "$hs_root/victim" "$hs_home/.local/bin/validate-agent-output"
third="$(hs_sync)"
assert_contains "change: host edit reported" "$third" "changed .config/kak/kakrc"
assert_eq       "change: new content copied" "colorscheme new" "$(cat "$hs_home/.config/kak/kakrc")"
assert_contains "change: planted symlink replaced" "$third" "changed .local/bin/validate-agent-output"
assert "change: planted symlink not followed" test ! -e "$hs_root/victim"
assert "change: replaced by a regular file" test -f "$hs_home/.local/bin/validate-agent-output" -a ! -L "$hs_home/.local/bin/validate-agent-output"

# removal: only manifest-tracked files, and only while unmodified
echo 'agent note' > "$hs_home/.config/kak/agent-created.kak"
echo 'user edit' >> "$hs_home/.config/kak/local.kak"
rm "$hs_host/.config/kak/kakrc" "$hs_host/.config/kak/local.kak"
fourth="$(hs_sync)"
assert_contains "remove: untracked-by-host synced file removed" "$fourth" "removed .config/kak/kakrc"
assert "remove: file gone" test ! -e "$hs_home/.config/kak/kakrc"
assert_contains "remove: locally modified copy kept" "$fourth" "kept .config/kak/local.kak"
assert "remove: modified copy still present" test -e "$hs_home/.config/kak/local.kak"
assert "remove: agent-created file untouched" test -e "$hs_home/.config/kak/agent-created.kak"
assert_eq       "remove: auth files still byte-identical" "$auth_before" \
  "$(sha256sum "$hs_home/.claude/.credentials.json" "$hs_home/.config/llm/keys.json")"
assert_absent   "remove: kept file no longer tracked" "$(cat "$hs_proj/.silo/snapshot-manifest.yaml")" "local.kak"

# a pre-existing identical file sync never wrote stays untracked and survives deselection
echo 'user owned' > "$hs_host/dotfiles-prv/kak/.config/kak/user.kak"
ln -s ../../dotfiles-prv/kak/.config/kak/user.kak "$hs_host/.config/kak/user.kak"
echo 'user owned' > "$hs_home/.config/kak/user.kak"
chmod "$(stat -c %a "$hs_host/dotfiles-prv/kak/.config/kak/user.kak")" "$hs_home/.config/kak/user.kak"
fifth="$(hs_sync -v)"
assert_contains "untracked: identical pre-existing file reported unchanged" "$fifth" "unchanged .config/kak/user.kak"
assert_absent   "untracked: not adopted into the manifest" "$(cat "$hs_proj/.silo/snapshot-manifest.yaml")" "user.kak"
rm "$hs_host/.config/kak/user.kak"
sixth="$(hs_sync)"
assert_absent   "untracked: deselection does not remove it" "$sixth" "removed .config/kak/user.kak"
assert_eq       "untracked: user file still present" "user owned" "$(cat "$hs_home/.config/kak/user.kak" 2>/dev/null)"

# config and home safety
chmod 664 "$hs_proj/.silo/silo.yaml"
out="$(hs_sync)"; rc=$?
assert_eq       "safety: group-writable silo.yaml exits 2" "2" "$rc"
assert_contains "safety: group-writable silo.yaml refused" "$out" "chmod go-w"
chmod 600 "$hs_proj/.silo/silo.yaml"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/]\n  paths: [~/.config/kak/]\n' > "$hs_proj/.silo/silo.yaml"
assert_contains "safety: root containing the host home refused" "$(hs_sync)" "contains the host home"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n  paths: [../etc/passwd]\n' > "$hs_proj/.silo/silo.yaml"
assert_contains "schema: path escaping ~ refused" "$(hs_sync)" "must be a normalized path inside ~"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n  path: [x]\n' > "$hs_proj/.silo/silo.yaml"
assert_contains "schema: unknown snapshot key refused" "$(hs_sync)" "unknown snapshot key(s): path"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n  paths: [~/.gitconfig]\n  git_identity: true\n' > "$hs_proj/.silo/silo.yaml"
assert_contains "schema: .gitconfig both copied and generated refused" "$(hs_sync)" "do not also list it"
for bad in 'paths: false' 'paths: null' 'roots: {}' 'exclude: ""' 'paths: 0'; do
  case "$bad" in roots:*) base='paths: []' ;; *) base='roots: [~/dotfiles-common]' ;; esac
  printf 'version: 1\nworkspace: cwd\nsnapshot:\n  %s\n  %s\n' "$base" "$bad" > "$hs_proj/.silo/silo.yaml"
  out="$(hs_sync)"; rc=$?
  assert_eq       "schema: '$bad' exits 2" "2" "$rc"
  assert_contains "schema: '$bad' must be a list" "$out" "must be a list"
done
assert "schema: invalid list leaves earlier snapshot in place" test -f "$hs_home/.local/bin/validate-agent-output"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n  paths: [~/.config/*/kakrc]\n' > "$hs_proj/.silo/silo.yaml"
assert_contains "schema: glob outside the last component refused" "$(hs_sync)" "only in its last component"
printf 'version: 1\nworkspace: cwd\n' > "$hs_proj/.silo/silo.yaml"
assert_contains "schema: missing snapshot section explained" "$(hs_sync)" "has no snapshot: section"
assert_contains "cli: home without sync shows usage" "$(hs_silo home)" "usage: silo home sync"
mkdir -p "$hs_proj/w"
assert_contains "path: project mode puts the home's ~/.local/bin first" \
  "$(cd "$hs_proj/w" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE HOME="$hs_host" "$REPO/run.sh" claude 2>&1)" \
  "-e PATH=/home/dev/.local/bin:/opt/npm-global/bin:"

# ticket-201: snapshot.vibe seeds .vibe/config.toml with the host providers, models and active models only
hv_host="$hs_root/vibe-host"; hv_proj="$hs_root/vibe-proj"
mkdir -p "$hv_host/.vibe" "$hv_proj/.silo"
cat > "$hv_host/.vibe/config.toml" <<'TOML'
active_model = "devstral-small"
theme = "auto"
enable_telemetry = true
[[providers]]
name = "mistral"
api_base = "https://api.mistral.ai/v1"
api_key_env_var = "MISTRAL_API_KEY"
api_key = "leaked-value"
extra_headers = { Authorization = "Bearer leaked-header" }
[[providers]]
name = "llamacpp"
api_base = "http://127.0.0.1:8080/v1"
api_key_env_var = ""
[[models]]
name = "devstral-small-latest"
provider = "mistral"
alias = "devstral-small"
temperature = 0.2
[[models]]
name = "local-model"
provider = "llamacpp"
alias = "local"
[[mcp_servers]]
name = "host-tool"
transport = "stdio"
command = "/home/host/bin/tool"
TOML
printf '{"cache":"host"}' > "$hv_host/.vibe/model_catalog_cache.json"
printf 'MISTRAL_API_KEY=leaked-env-value\n' > "$hv_host/.vibe/.env"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n' > "$hv_proj/.silo/silo.yaml"
chmod 600 "$hv_proj/.silo/silo.yaml"
hv_sync() { (cd "$hv_proj" && env -u GIT_CONFIG_GLOBAL HOME="$hv_host" "$REPO/silo" home sync "$@" 2>&1); }
hv_conf="$hv_proj/.silo-home/.vibe/config.toml"
out="$(hv_sync)"
assert_contains "vibe: sync reports the generated seed" "$out" "added .vibe/config.toml"
assert_eq       "vibe: the seed is private" "600" "$(stat -c %a "$hv_conf")"
assert_eq       "vibe: active model kept" "devstral-small" "$(python3 -c 'import sys,tomllib;print(tomllib.load(open(sys.argv[1],"rb"))["active_model"])' "$hv_conf")"
assert_eq       "vibe: provider and model of the host kept" "mistral|MISTRAL_API_KEY|devstral-small-latest|0.2" \
  "$(python3 -c 'import sys,tomllib;d=tomllib.load(open(sys.argv[1],"rb"));p,m=d["providers"],d["models"];print(p[0]["name"],p[0]["api_key_env_var"],m[0]["name"],m[0]["temperature"],sep="|");assert len(p)==1==len(m)' "$hv_conf")"
for leak in leaked-value leaked-header leaked-env-value llamacpp local-model host-tool mcp_servers theme enable_telemetry; do
  assert_absent "vibe: seed leaves out $leak" "$(cat "$hv_conf")" "$leak"
done
assert "vibe: host caches are not copied" test ! -e "$hv_proj/.silo-home/.vibe/model_catalog_cache.json"
assert "vibe: host .env is never copied" test ! -e "$hv_proj/.silo-home/.vibe/.env"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/.vibe]\n  paths: [~/.vibe/.env]\n' > "$hv_proj/.silo/silo.yaml"
assert_contains "vibe: listing .vibe/.env as a snapshot path is refused" "$(hv_sync)" "refused .vibe/.env"
assert "vibe: the refused .env is not written" test ! -e "$hv_proj/.silo-home/.vibe/.env"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n' > "$hv_proj/.silo/silo.yaml"
assert_contains "vibe: a second sync changes nothing" "$(hv_sync)" "0 added, 0 changed, 0 removed"
printf 'active_model = "mine"\n' > "$hv_conf"
sed -i 's/devstral-small"/devstral-small-latest"/' "$hv_host/.vibe/config.toml"
out="$(hv_sync)"
assert_contains "vibe: a home edit is kept on a later sync" "$out" "kept .vibe/config.toml"
assert_eq       "vibe: the edited file is untouched" 'active_model = "mine"' "$(cat "$hv_conf")"
rm -f "$hv_conf"; hv_sync >/dev/null
assert_eq       "vibe: deleting the file reseeds the new host value" "devstral-small-latest" \
  "$(python3 -c 'import sys,tomllib;print(tomllib.load(open(sys.argv[1],"rb"))["active_model"])' "$hv_conf")"
sed -i 's/devstral-small-latest"$/devstral-small"/' "$hv_host/.vibe/config.toml"
sed -i 's/^active_model = .*/active_model = "mistral-5-0-flash"/' "$hv_host/.vibe/config.toml"
hv_sync >/dev/null
assert_eq       "vibe: an untouched seed follows the host" "mistral-5-0-flash" \
  "$(python3 -c 'import sys,tomllib;print(tomllib.load(open(sys.argv[1],"rb"))["active_model"])' "$hv_conf")"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n  vibe: false\n' > "$hv_proj/.silo/silo.yaml"
assert_contains "vibe: vibe: false removes the untouched seed" "$(hv_sync)" "removed .vibe/config.toml"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n  paths: [~/.vibe/config.toml]\n' > "$hv_proj/.silo/silo.yaml"
assert_contains "vibe: listing the file as a path as well is refused" "$(hv_sync)" "do not also list it"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n  vibe: maybe\n' > "$hv_proj/.silo/silo.yaml"
assert_contains "vibe: a non-boolean key is refused" "$(hv_sync)" "snapshot.vibe must be true or false"
rm -rf "$hv_host/.vibe"
printf 'version: 1\nworkspace: cwd\nsnapshot:\n  roots: [~/dotfiles-common]\n' > "$hv_proj/.silo/silo.yaml"
assert_absent   "vibe: a host without vibe config is silent" "$(hv_sync)" ".vibe"
scaffold="$(cd "$hs_root" && mkdir -p sc && cd sc && env HOME="$hv_host" "$REPO/silo" init --yes 2>&1; cat .silo/silo.yaml 2>/dev/null)"
assert_contains "vibe: silo init scaffolds the vibe key" "$scaffold" "  vibe: true"

if [ "$hs_test_standalone" = 1 ]; then
  t_summary
  exit $?
fi
