#!/usr/bin/env bash
# 38-project-build-context.sh — `silo build --context-only` (ticket-092): host sources become regular
# files, no credentials enter .silo/build/, dirty or secret-bearing inputs are refused, and the
# launch-time pi seed merge keeps user edits. Offline; no image is built.
# Standalone: bash test/38-project-build-context.sh   (also sourced by test.sh quick)

bc_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  bc_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

bc_root="$(mktemp -d)"; T_TMP+=("$bc_root")
bc_root="$(cd "$bc_root" && pwd -P)"
bc_host="$bc_root/host"
bc_proj="$bc_root/proj"
bc_ctx="$bc_proj/.silo/build"
bc_harness="$bc_host/Projekty/pi-acp-harness"
bc_pis_rel=".config/pi-private/settings.json"
bc_pis="$bc_host/$bc_pis_rel"

bc_silo() { (cd "$bc_proj" && env -u GIT_CONFIG_GLOBAL SILOAI_PODMAN_REMOTE=0 HOME="$bc_host" "$REPO/silo" "$@" 2>&1); }
bc_git() { git -C "$bc_harness" -c user.name=t -c user.email=t@example.invalid "$@" >/dev/null 2>&1; }

# fixture host: the dotfiles-prv pi package Stow-folded into ~/.config, linked helpers, and secrets
mkdir -p "$bc_host/dotfiles-prv/pi/.config/pi-private" "$bc_host/dotfiles-prv/pi/.local/bin" \
  "$bc_host/dotfiles-common/bin/.local/bin" "$bc_host/.local/bin" "$bc_host/.config/tinfoil" \
  "$bc_host/.pi/agent" "$bc_host/dotfiles-prv/bai/.pi/agent" "$bc_harness" "$bc_proj/.silo"
cat > "$bc_host/dotfiles-prv/pi/.config/pi-private/settings.json" <<'EOF'
{"packages": ["~/Projekty/pi-acp-harness", "npm:pi-btw@0.8.1", "npm:@tinfoilsh/pi-provider@0.1.2"],
 "acp": {"agents": {"claude": {"command": "claude-agent-acp"}}},
 "powerline": {"secondaryOverflow": "wrap"}}
EOF
echo '{"providers": {"tinfoil": {"modelOverrides": {}}}}' > "$bc_host/dotfiles-prv/pi/.config/pi-private/models.json"
echo '.' > "$bc_host/dotfiles-prv/pi/.config/pi-private/tinfoil-models.jq"
echo '{"providers": {"local": {"apiKey": "local", "baseUrl": "http://host.containers.internal:1/v1"}}}' \
  > "$bc_host/dotfiles-prv/bai/.pi/agent/models.json"
printf '#!/bin/sh\necho setup\n' > "$bc_host/dotfiles-prv/pi/.local/bin/setup-private-pi"
printf '#!/bin/sh\necho key\n' > "$bc_host/dotfiles-prv/pi/.local/bin/tinfoil-api-key"
printf '#!/bin/sh\necho ok\n' > "$bc_host/dotfiles-common/bin/.local/bin/validate-agent-output"
chmod 755 "$bc_host"/dotfiles-prv/pi/.local/bin/* "$bc_host/dotfiles-common/bin/.local/bin/validate-agent-output"
ln -s ../dotfiles-prv/pi/.config/pi-private "$bc_host/.config/pi-private"
ln -s ../../dotfiles-prv/pi/.local/bin/setup-private-pi "$bc_host/.local/bin/setup-private-pi"
ln -s ../../dotfiles-prv/pi/.local/bin/tinfoil-api-key "$bc_host/.local/bin/tinfoil-api-key"
ln -s ../../dotfiles-common/bin/.local/bin/validate-agent-output "$bc_host/.local/bin/validate-agent-output"
ln -s ../../dotfiles-prv/bai/.pi/agent/models.json "$bc_host/.pi/agent/models.json"
echo '{"anthropic": {"type": "oauth"}}' > "$bc_host/.pi/agent/auth.json"
echo 'tinfoil-fixture-secret' > "$bc_host/.config/tinfoil/api-key"
echo '{"name": "pi-acp-harness", "version": "0.0.0"}' > "$bc_harness/package.json"
echo 'index' > "$bc_harness/index.js"
git -C "$bc_harness" init -q
bc_git add package.json index.js
bc_git commit -m init
echo 'TOKEN=untracked' > "$bc_harness/.env"
printf 'version: 1\nname: fixture\nworkspace: cwd\nsnapshot:\n  roots:\n    - ~/dotfiles-common\n    - ~/dotfiles-prv\n  paths: []\n' \
  > "$bc_proj/.silo/silo.yaml"
chmod 700 "$bc_proj/.silo"; chmod 600 "$bc_proj/.silo/silo.yaml"

# WHY: this phase checks the custom-layer context; silo init writes the template unchanged only for layer custom.
out="$(SILOAI_LAYER=custom bc_silo init --containerfile)"; rc=$?
assert_eq       "init --containerfile: exit 0" "0" "$rc"
assert          "init --containerfile: template copied" cmp -s "$REPO/templates/project/Containerfile" "$bc_proj/.silo/Containerfile"
assert_eq       "init --containerfile: mode 0600" "600" "$(stat -c %a "$bc_proj/.silo/Containerfile")"
out="$(SILOAI_LAYER=custom bc_silo init --containerfile)"; rc=$?
assert_eq       "init --containerfile: refuses to overwrite" "2" "$rc"

bc_tree_id="$(printf '%s' "$(cd "$bc_proj" && pwd -P)" | sha256sum | cut -d' ' -f1)"
bc_tag="silo-fixture-$bc_tree_id"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq       "context: exit 0" "0" "$rc"
assert_contains "context: tag from silo.yaml name" "$out" "image: ${bc_tag}:latest"
assert_eq       "context: no symlinks" "" "$(find "$bc_ctx" -type l)"
assert_eq       "context: only regular files and dirs" "" "$(find "$bc_ctx" ! -type f ! -type d)"
assert_eq       "context: no credential files" "" \
  "$(find "$bc_ctx" \( -name auth.json -o -name api-key -o -name keys.json -o -name '.env*' -o -name tinfoil-api-key \))"
assert          "context: tinfoil key value absent" \
  bash -c '! grep -rqa tinfoil-fixture-secret "$1" && ! tar -xOf "$1/pi/pi-acp-harness.tar" | grep -a tinfoil-fixture-secret >/dev/null' _ "$bc_ctx"
assert          "context: linked settings copied" cmp -s "$bc_pis" "$bc_ctx/pi/${bc_pis_rel#.config/}"
assert          "context: host models file copied" cmp -s "$bc_host/.pi/agent/models.json" "$bc_ctx/pi/agent/models.json"
assert          "context: validate-agent-output executable" test -x "$bc_ctx/bin/validate-agent-output"
# WHY: sync-pi-tools and its probe are optional; absent here, the build above still succeeded
assert_eq       "context: no sync-pi-tools without the host files" "" \
  "$(ls "$bc_ctx/bin/sync-pi-tools" "$bc_ctx/pi/libexec/pi-private/pi-builtin-tools.ts" 2>/dev/null)"
mkdir -p "$bc_host/dotfiles-prv/pi/.local/libexec/pi-private" "$bc_host/.local/libexec"
printf '#!/bin/sh\necho sync\n' > "$bc_host/dotfiles-prv/pi/.local/bin/sync-pi-tools"; chmod 755 "$bc_host/dotfiles-prv/pi/.local/bin/sync-pi-tools"
echo 'console.log("[]");' > "$bc_host/dotfiles-prv/pi/.local/libexec/pi-private/pi-builtin-tools.ts"
ln -s ../../dotfiles-prv/pi/.local/bin/sync-pi-tools "$bc_host/.local/bin/sync-pi-tools"
ln -s ../../dotfiles-prv/pi/.local/libexec/pi-private "$bc_host/.local/libexec/pi-private"
out="$(bc_silo build --context-only 2>&1)"; rc=$?
assert_eq       "context: sync-pi-tools and probe build" "0" "$rc"
assert          "context: sync-pi-tools executable regular file" test -x "$bc_ctx/bin/sync-pi-tools" -a -f "$bc_ctx/bin/sync-pi-tools"
assert          "context: probe copied" cmp -s "$bc_host/dotfiles-prv/pi/.local/libexec/pi-private/pi-builtin-tools.ts" "$bc_ctx/pi/libexec/pi-private/pi-builtin-tools.ts"
assert_eq       "context: probe recorded in build-info" "true" "$(jq -r '.files | has("pi/libexec/pi-private/pi-builtin-tools.ts") and has("bin/sync-pi-tools")' "$bc_ctx/build-info.json")"
assert_eq       "context: files are world-readable for COPY" "644" "$(stat -c %a "$bc_ctx/pi/${bc_pis_rel#.config/}")"
assert_eq       "context: harness archive is tracked files only" $'index.js\npackage.json' "$(tar -tf "$bc_ctx/pi/pi-acp-harness.tar" | sort)"
assert_eq       "context: harness commit recorded" "$(git -C "$bc_harness" rev-parse HEAD)" \
  "$(jq -r .pi_acp_harness_commit "$bc_ctx/build-info.json")"
assert_eq       "context: seed maps the harness to /opt" "/opt/pi-acp-harness" "$(jq -r '.settings.packages[0]' "$bc_ctx/pi/seed.json")"
assert_eq       "context: seed keeps npm pins" "npm:pi-btw@0.8.1" "$(jq -r '.settings.packages[1]' "$bc_ctx/pi/seed.json")"
assert_eq       "context: seed adds default agy ACP agent" "agy acp --dangerously-skip-permissions" \
  "$(jq -r '[.settings.acp.agents.agy.command, (.settings.acp.agents.agy.args[]?)] | join(" ")' "$bc_ctx/pi/seed.json")"
assert_eq       "context: seed adds default vibe ACP agent" "vibe-acp 0 auto-approve" \
  "$(jq -r '[.settings.acp.agents.vibe.command, (.settings.acp.agents.vibe.args | length), .settings.acp.agents.vibe.env.VIBE_DEFAULT_AGENT] | join(" ")' "$bc_ctx/pi/seed.json")"

echo 'changed' >> "$bc_harness/index.js"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq       "dirty harness: exit 2" "2" "$rc"
assert_contains "dirty harness: clear refusal" "$out" "has uncommitted changes"
git -C "$bc_harness" checkout -q -- index.js

cp "$bc_host/dotfiles-prv/bai/.pi/agent/models.json" "$bc_root/models.orig"
echo '{"providers": {"x": {"apiKey": "plainvalue-0123456789abcdef"}}}' > "$bc_host/dotfiles-prv/bai/.pi/agent/models.json"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq       "literal apiKey: exit 2" "2" "$rc"
assert_contains "literal apiKey: names the field" "$out" "providers.x.apiKey"
printf '{"k": "%s"}\n' "sk-ant-$(printf 'a%.0s' $(seq 1 30))" > "$bc_host/dotfiles-prv/bai/.pi/agent/models.json"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq       "token pattern: exit 2" "2" "$rc"
assert_contains "token pattern: refused" "$out" "matches a token pattern"
assert_absent   "token pattern: value not printed" "$out" "aaaaaaaaaaaaaaaaaaaa"
cp "$bc_root/models.orig" "$bc_host/dotfiles-prv/bai/.pi/agent/models.json"

mkdir -p "$bc_root/elsewhere"; printf '#!/bin/sh\n' > "$bc_root/elsewhere/v"
ln -sfn "$bc_root/elsewhere/v" "$bc_host/.local/bin/validate-agent-output"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq       "outside roots: exit 2" "2" "$rc"
assert_contains "outside roots: names the file" "$out" "validate-agent-output"
assert          "refused build keeps the previous context" test -f "$bc_ctx/pi/seed.json"
assert_eq       "refused build leaves no staging dir" "" "$(find "$bc_proj/.silo" -maxdepth 1 -name '.build-*')"
ln -sfn ../../dotfiles-common/bin/.local/bin/validate-agent-output "$bc_host/.local/bin/validate-agent-output"

# build.pi_acp_harness picks the harness source on its own; the pi-private settings path stays the slot
bc_alt="$bc_root/elsewhere/alt-harness"
mkdir -p "$bc_alt"
echo '{"name": "pi-acp-harness", "version": "9.9.9"}' > "$bc_alt/package.json"
echo 'alternate' > "$bc_alt/alt-marker.js"
git -C "$bc_alt" init -q
git -C "$bc_alt" -c user.name=t -c user.email=t@example.invalid add package.json alt-marker.js >/dev/null 2>&1
git -C "$bc_alt" -c user.name=t -c user.email=t@example.invalid commit -qm alt >/dev/null 2>&1
cp "$bc_proj/.silo/silo.yaml" "$bc_root/silo.yaml.orig"
printf 'build:\n  pi_acp_harness: %s\n' "$bc_alt" >> "$bc_proj/.silo/silo.yaml"
echo 'dirty default checkout' >> "$bc_harness/index.js"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq       "alt harness: exit 0 with unchanged pi settings" "0" "$rc"
assert_eq       "alt harness: archive comes from build.pi_acp_harness" $'alt-marker.js\npackage.json' "$(tar -tf "$bc_ctx/pi/pi-acp-harness.tar" | sort)"
assert_eq       "alt harness: its commit recorded" "$(git -C "$bc_alt" rev-parse HEAD)" "$(jq -r .pi_acp_harness_commit "$bc_ctx/build-info.json")"
assert_eq       "alt harness: source recorded" "$bc_alt" "$(jq -r .pi_acp_harness_source "$bc_ctx/build-info.json")"
assert_eq       "alt harness: install slot is still the settings path" "Projekty/pi-acp-harness" "$(jq -r .pi_local_package "$bc_ctx/build-info.json")"
assert_eq       "alt harness: seed maps the settings entry to /opt" "/opt/pi-acp-harness ~/Projekty/pi-acp-harness" \
  "$(jq -r '"\(.settings.packages[0]) \(.replaces[0])"' "$bc_ctx/pi/seed.json")"
echo 'changed' >> "$bc_alt/alt-marker.js"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq       "alt harness: dirty configured checkout refused" "2" "$rc"
assert_contains "alt harness: refusal names the configured path" "$out" "$bc_alt has uncommitted changes"
git -C "$bc_alt" checkout -q -- alt-marker.js
git -C "$bc_harness" checkout -q -- index.js
cp "$bc_root/silo.yaml.orig" "$bc_proj/.silo/silo.yaml"
cp "$bc_pis" "$bc_root/settings.orig"
jq '.packages += ["~/other/local-pkg"]' "$bc_root/settings.orig" > "$bc_pis"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq       "two local pi packages: exit 2" "2" "$rc"
assert_contains "two local pi packages: clear refusal" "$out" "only one, the pi-acp-harness, can be baked"
jq '.packages[0] = "~/../escape"' "$bc_root/settings.orig" > "$bc_pis"
out="$(bc_silo build --context-only)"; rc=$?
assert_contains "local pi package escaping ~ refused" "$out" "must be a path below ~"
cp "$bc_root/settings.orig" "$bc_pis"

# agy credential basenames (ticket-109): refused as harness archive members and in the build context
for name in antigravity-oauth-token plugin-secrets.json credential-user-scope; do
  mkdir -p "$bc_harness/conf"; echo 'fixture-not-a-credential' > "$bc_harness/conf/$name"
  bc_git add "conf/$name"; bc_git commit -m "add $name"
  out="$(bc_silo build --context-only)"; rc=$?
  assert_eq       "harness member $name: exit 2" "2" "$rc"
  assert_contains "harness member $name: refused by name" "$out" "archive contains a credential-named file: conf/$name"
  bc_git rm -q "conf/$name"; bc_git commit -m "drop $name"
done
assert          "agy basenames: earlier context kept" test -f "$bc_ctx/pi/seed.json"
assert_eq       "agy basenames: no staging dir left" "" "$(find "$bc_proj/.silo" -maxdepth 1 -name '.build-*')"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq       "agy basenames: clean harness builds again" "0" "$rc"

# distro (ticket-120): silo.yaml distro: picks the FROM image; the default is debian (ticket-143)
bc_yaml="$(cat "$bc_proj/.silo/silo.yaml")"
bc_distro() { { printf '%s\n' "$bc_yaml"; [ -z "$1" ] || printf '%s\n' "$1"; } > "$bc_proj/.silo/silo.yaml"; }
bc_info() { jq -r "$1" "$bc_ctx/build-info.json"; }
assert_eq       "distro: default is debian" "debian siloai-custom-debian:latest" "$(bc_info '.distro + " " + .base')"
assert          "distro: template FROM copied unchanged" cmp -s "$bc_proj/.silo/Containerfile" "$bc_ctx/Containerfile"
for bc_d in debian fedora tumbleweed; do
  bc_distro "distro: $bc_d"
  out="$(bc_silo build --context-only)"; rc=$?
  assert_eq "distro: $bc_d: exit 0" "0" "$rc"
  assert_eq "distro: $bc_d: FROM siloai-custom-$bc_d" "$bc_d siloai-custom-$bc_d:latest" "$(bc_info '.distro + " " + .base')"
done
for bc_v in arch Debian '""' null '[fedora]' ''; do
  bc_distro "distro: $bc_v"
  out="$(bc_silo build --context-only)"; rc=$?
  assert_eq       "distro: '$bc_v' refused" "2" "$rc"
  assert_contains "distro: '$bc_v' message" "$out" "distro must be one of debian, fedora, tumbleweed (default debian)"
done
bc_template_sum="$(sha256sum < "$bc_proj/.silo/Containerfile")"
cp "$bc_proj/.silo/Containerfile" "$bc_root/Containerfile.template"
# WHY: the pre-ticket-132 form: no BASE_IMAGE, the adapters on a per-distro agent builder, FROM the Debian alias.
# An existing tree keeps such a file; it still builds after ticket-139 moved the adapters into the custom image.
cat > "$bc_proj/.silo/Containerfile" <<'LEGACY'
FROM siloai-${SILO_DISTRO}-agent-build:latest AS acp-adapters
RUN npm install -g pi-acp@0.0.34
FROM siloai-custom:latest
COPY --from=acp-adapters --chown=dev:dev /opt/npm-global/ /opt/npm-global/
COPY bin/ /usr/local/bin/
COPY pi/ /opt/silo-pi/
LEGACY
bc_legacy_sum="$(sha256sum < "$bc_proj/.silo/Containerfile")"
for bc_d in "" debian fedora; do
  bc_distro "${bc_d:+distro: $bc_d}"; bc_want="${bc_d:-debian}"
  out="$(bc_silo build --context-only)"; rc=$?
  assert_eq       "legacy FROM, distro ${bc_d:-default}: exit 0" "0" "$rc"
  assert_contains "legacy FROM, distro ${bc_d:-default}: note" "$out" "FROM siloai-custom:latest builds FROM siloai-custom-$bc_want:latest"
  assert_contains "legacy FROM, distro ${bc_d:-default}: agent builder note" "$out" 'FROM siloai-${SILO_DISTRO}-agent-build:latest builds FROM siloai-agent-build:latest'
  assert_eq       "legacy FROM, distro ${bc_d:-default}: context adapter stage" "FROM siloai-agent-build:latest AS acp-adapters" \
    "$(grep '^FROM ' "$bc_ctx/Containerfile" | sed -n '1p')"
  assert_eq       "legacy FROM, distro ${bc_d:-default}: no BASE_IMAGE argument" '""' "$(bc_info '.base_image_arg | tojson')"
  # ticket-127: the template's adapter stage comes first; the image is built FROM the last line
  assert_eq       "legacy FROM, distro ${bc_d:-default}: context FROM line" "FROM siloai-custom-$bc_want:latest" \
    "$(grep '^FROM ' "$bc_ctx/Containerfile" | tail -n 1)"
  assert_eq       "legacy FROM, distro ${bc_d:-default}: .silo/Containerfile untouched" "$bc_legacy_sum" \
    "$(sha256sum < "$bc_proj/.silo/Containerfile")"
done
for bc_from in "siloai-debian:latest" "localhost/siloai-custom-fedora:latest" "siloai-custom-debian"; do
  printf 'FROM %s\n' "$bc_from" > "$bc_proj/.silo/Containerfile"; bc_distro "distro: tumbleweed"
  out="$(bc_silo build --context-only)"; rc=$?
  assert_eq       "FROM $bc_from with distro: tumbleweed refused" "2" "$rc"
  assert_contains "FROM $bc_from with distro: tumbleweed message" "$out" "but silo.yaml selects distro: tumbleweed"
done
printf 'FROM siloai-tumbleweed:latest\n' > "$bc_proj/.silo/Containerfile"
assert_eq "FROM the public base of the selected distro" "0" "$(bc_silo build --context-only >/dev/null; echo $?)"
printf 'FROM docker.io/library/alpine:3\n' > "$bc_proj/.silo/Containerfile"
assert_eq "FROM a non-siloai image builds as written" "0" "$(bc_silo build --context-only >/dev/null; echo $?)"
printf '# FROM siloai-debian:latest\n' > "$bc_proj/.silo/Containerfile"
assert_contains "no FROM instruction refused" "$(bc_silo build --context-only)" "Containerfile has no FROM instruction"
cp "$bc_root/Containerfile.template" "$bc_proj/.silo/Containerfile"; bc_distro "distro: fedora"
bc_silo build --context-only >/dev/null
assert_eq "template restored" "$bc_template_sum" "$(sha256sum < "$bc_proj/.silo/Containerfile")"
bc_fake="$bc_root/fakebin"; mkdir -p "$bc_fake"
# BC_STUB_STORE: a store of "<id> <parent or -> <comma-separated tags or ->" lines. build adds a staging
# image on an intermediate whose parent is BC_STUB_FROM (a failed build adds only the intermediate, as
# podman leaves its layers untagged); tag adds a name; rmi untags and deletes an untagged, childless image
# and, unless --no-prune, its dangling parents too, as podman does.
cat > "$bc_fake/podman" <<'EOF'
#!/bin/sh
[ -z "${BC_STUB_CALLS:-}" ] || echo "$*" >> "$BC_STUB_CALLS.raw"
# WHY: silo build puts podman's global --default-mounts-file before `build` (ticket-166); calls lists the subcommands.
[ "${1:-}" != --default-mounts-file=/dev/null ] || shift
[ -z "${BC_STUB_CALLS:-}" ] || echo "$*" >> "$BC_STUB_CALLS"
S="${BC_STUB_STORE:-}"
if [ -n "$S" ]; then
  last=""; for a in "$@"; do last="$a"; done
  case "$1" in
    build)
      tag="$(printf '%s\n' "$@" | sed -n '/^-t$/{n;p;}')"
      echo "sha256:stagemid ${BC_STUB_FROM:--} -" >> "$S"
      [ "${BC_STUB_BUILD_FAIL:-}" = 1 ] && exit 1
      echo "sha256:staged sha256:stagemid $tag" >> "$S" ;;
    tag)
      [ "${BC_STUB_TAG_FAIL:-}" != 1 ] || exit 1
      awk -v s="$2" -v d="$3" '{ if ($1 == s) $3 = $3 "," d } 1' "$S" > "$S.n"; mv "$S.n" "$S" ;;
    rmi)
      prune=1; for a in "$@"; do [ "$a" = --no-prune ] && prune=""; done
      id="$(awk -v r="$last" '{ n = split($3, t, ","); for (i = 1; i <= n; i++) if (t[i] == r) print $1 }' "$S")"
      [ -n "$id" ] || { echo "Error: $last: image not known" >&2; exit 1; }
      awk -v r="$last" '{ n = split($3, t, ","); o = ""; for (i = 1; i <= n; i++) if (t[i] != r) o = o (o == "" ? "" : ",") t[i]; $3 = (o == "" ? "-" : o) } 1' "$S" > "$S.n"; mv "$S.n" "$S"
      while [ -n "$id" ] && [ "$id" != - ] && awk -v i="$id" '$1 == i && $3 == "-" { f = 1 } END { exit !f }' "$S" \
            && ! awk -v i="$id" '$2 == i { f = 1 } END { exit !f }' "$S"; do
        parent="$(awk -v i="$id" '$1 == i { print $2 }' "$S")"
        awk -v i="$id" '$1 != i' "$S" > "$S.n"; mv "$S.n" "$S"
        [ -n "$prune" ] || break
        id="$parent"
      done
      exit 0 ;;
  esac
fi
case "$1 $2 $3" in
  "image inspect --format") [ "${BC_STUB_MISSING:-}" = 1 ] && exit 125
    case "$5" in *-agent-build:*) [ "${BC_STUB_STAGE_MISSING:-}" = 1 ] && exit 125 ;; esac
    case "$4" in
      '{{.Id}}') echo sha256:staged ;;
      *io.siloai.project.tree*) printf 'sha256:staged %s %s\n' "${BC_STUB_TREE-none}" "${BC_STUB_LABEL-}" ;;
      *) printf '%s\n' "${BC_STUB_LABEL-}" ;;
    esac ;;
  "image inspect "*) [ "${BC_STUB_MISSING:-}" = 1 ] && exit 125 ;;
  build\ *) [ "${BC_STUB_BUILD_FAIL:-}" = 1 ] && exit 1 ;;
esac
case " $* " in
  *" --entrypoint cat "*"/etc/os-release "*) printf 'NAME=stub\nID=%s\n' "${BC_STUB_OS-}" ;;
esac
exit 0
EOF
chmod +x "$bc_fake/podman"
printf '#!/bin/sh\nexit 0\n' > "$bc_host/dotfiles-common/bin/.local/bin/sync-private-models"
ln -s ../../dotfiles-common/bin/.local/bin/sync-private-models "$bc_host/.local/bin/sync-private-models"
bc_base() {
  (cd "$bc_proj" && HOME="$bc_host" BC_STUB_OS=fedora "$REPO/dist/silo-core" project_image --runtime "$bc_fake/podman" >/dev/null) && echo ok
}
assert_eq       "base check: matching label" "ok" "$(BC_STUB_LABEL=fedora bc_base 2>&1)"
assert_eq       "base check: unlabelled base" "ok" "$(BC_STUB_LABEL='' bc_base 2>&1)"
assert_contains "base check: conflicting label refused" "$(BC_STUB_LABEL=debian bc_base 2>&1)" \
  "labelled io.siloai.distro=debian, but silo.yaml selects distro: fedora"
assert_contains "base check: missing custom base names its build" "$(BC_STUB_MISSING=1 bc_base 2>&1)" \
  "base image siloai-custom-fedora:latest is not built (build it with siloai-custom/build.sh --distro fedora)"
# ticket-139: the template builds FROM its base alone, so it names no stage image and needs no local agent builder
assert_eq       "base check: the template names no stage image" '[]' "$(bc_info '.stage_images | tostring')"
assert_eq       "base check: the template needs no agent builder" "ok" "$(BC_STUB_LABEL=fedora BC_STUB_STAGE_MISSING=1 bc_base 2>&1)"
assert_eq       "template: no stage on the agent builder" "" "$(grep -n 'agent-build\|AS acp-adapters' "$REPO/templates/project/Containerfile")"
assert_eq       "template: one FROM, the base" "FROM \${BASE_IMAGE}" "$(grep '^FROM ' "$REPO/templates/project/Containerfile")"
assert_eq       "template: Debian is the default distro" "ARG SILO_DISTRO=debian" "$(grep '^ARG SILO_DISTRO=' "$REPO/templates/project/Containerfile")"
# ticket-127: an older .silo/Containerfile's adapter stage is FROM the base's agent-build stage image; podman
# builds with --pull=never, so a missing stage image is named before the build
printf 'FROM siloai-agent-build:latest AS acp-adapters\nRUN true\nFROM ${BASE_IMAGE}\n' > "$bc_proj/.silo/Containerfile"
bc_silo build --context-only >/dev/null
assert_eq       "base check: an older adapter stage image is listed" '["siloai-agent-build:latest"]' "$(bc_info '.stage_images | tostring')"
assert_contains "base check: a missing stage image names the base build" "$(BC_STUB_LABEL=fedora BC_STUB_STAGE_MISSING=1 bc_base 2>&1)" \
  "stage image siloai-agent-build:latest is not built (build it with siloai/build.sh --distro fedora)"
cp "$bc_root/Containerfile.template" "$bc_proj/.silo/Containerfile"; bc_silo build --context-only >/dev/null

# build: the project tag moves only after the built image's /etc/os-release matches silo.yaml (stub runtime)
bc_calls="$bc_root/calls"
bc_build() {
  local manifest=()
  [ -z "${BC_MANIFEST:-}" ] || manifest=(--candidate-manifest "$BC_MANIFEST")
  : > "$bc_calls"; : > "$bc_calls.raw"
  (cd "$bc_proj" && BC_STUB_CALLS="$bc_calls" env -u GIT_CONFIG_GLOBAL HOME="$bc_host" SILOAI_PODMAN_REMOTE=0 \
    "$REPO/dist/silo-core" project_image --runtime "$bc_fake/podman" "${manifest[@]}" 2>&1)
}
for bc_os in debian opensuse-tumbleweed alpine ''; do
  out="$(BC_STUB_LABEL=fedora BC_STUB_OS="$bc_os" bc_build)"; rc=$?
  assert_eq       "build: final image ID=${bc_os:-<none>} under distro: fedora refused" "2" "$rc"
  assert_contains "build: ID=${bc_os:-<none>} message" "$out" "but silo.yaml selects distro: fedora; ${bc_tag}:latest was left unchanged"
  assert_absent   "build: ID=${bc_os:-<none>} never tags ${bc_tag}:latest" "$(grep '^tag ' "$bc_calls")" "${bc_tag}:latest"
  assert_contains "build: ID=${bc_os:-<none>} staging tag removed" "$(grep '^rmi ' "$bc_calls")" "rmi --no-prune ${bc_tag}:building-"
done
# ticket-123: a failed build leaves an untagged image whose dangling parent may be another project's image
# named by ID in FROM; a plain rmi of the staging tag would delete that parent too.
out="$(BC_STUB_LABEL=fedora BC_STUB_OS=fedora BC_STUB_BUILD_FAIL=1 bc_build)"; rc=$?
assert_eq       "build: a failed build is an error" "1" "$rc"
assert_contains "build: a failed build removes its staging tag with --no-prune" "$(grep '^rmi ' "$bc_calls")" "rmi --no-prune ${bc_tag}:building-"
assert_absent   "build: a failed build moves no tag" "$(grep '^tag ' "$bc_calls")" "${bc_tag}:latest"
assert_eq       "build: every staging rmi uses --no-prune" "" "$(grep '^rmi ' "$bc_calls" | grep -v '^rmi --no-prune ')"
# ticket-123: with an image store. A refused build's staging tag is its image's only tag, and the image's
# dangling ancestors may end in another project's image named by ID in FROM; a plain rmi deletes them all.
bc_store="$bc_root/store"
printf '%s\n' "sha256:foreign-parent - -" > "$bc_store"
out="$(BC_STUB_STORE="$bc_store" BC_STUB_FROM=sha256:foreign-parent BC_STUB_LABEL=fedora BC_STUB_OS=debian bc_build)"; rc=$?
assert_eq       "store: the refused build is an error" "2" "$rc"
assert_contains "store: the refused build's foreign dangling parent is kept" "$(cat "$bc_store")" "sha256:foreign-parent - -"
assert_absent   "store: the refused staging image is removed" "$(cat "$bc_store")" "sha256:staged "
assert_absent   "store: no staging tag is left" "$(cat "$bc_store")" "building-"
printf '%s\n' "sha256:foreign-parent - -" > "$bc_store"
out="$(BC_STUB_STORE="$bc_store" BC_STUB_FROM=sha256:foreign-parent BC_STUB_LABEL=fedora BC_STUB_OS=fedora BC_STUB_BUILD_FAIL=1 bc_build)"; rc=$?
assert_eq       "store: a failed build is an error and keeps the foreign parent" "1:present" \
  "$rc:$(grep -q '^sha256:foreign-parent ' "$bc_store" && echo present)"
out="$(BC_STUB_LABEL='' BC_STUB_OS=fedora bc_build)"; rc=$?
assert_eq       "build: unlabelled base, final image fedora: exit 0" "0" "$rc"
assert_contains "build: built into a staging tag" "$(grep '^build ' "$bc_calls")" "-t ${bc_tag}:building-"
assert_contains "build: the runtime build runs with mounts.conf injection off" "$(grep ' build ' "$bc_calls.raw")" "--default-mounts-file=/dev/null build --pull=never "
assert_contains "build: staging tag retagged as the project tag" "$(grep '^tag ' "$bc_calls")" " ${bc_tag}:latest"
assert_contains "build: staging tag removed after the retag" "$(grep '^rmi ' "$bc_calls")" "rmi --no-prune ${bc_tag}:building-"
assert_contains "build: os-release read without network" "$(grep '^run ' "$bc_calls")" "run --rm --network=none --entrypoint cat ${bc_tag}:building-"
assert_contains "build: os-release read with mounts.conf injection off" "$(grep ' run ' "$bc_calls.raw")" "--default-mounts-file=/dev/null run --rm --network=none "
# WHY: the rebuild job's candidate mode leaves the image as <name>:candidate and never moves the project tag
out="$(SILOAI_BUILD_CANDIDATE=1 BC_STUB_LABEL='' BC_STUB_OS=fedora bc_build)"; rc=$?
assert_eq       "build candidate: exit 0 and the candidate is named" "0:${bc_tag}:candidate" "$rc:$(awk '/^image:/ {print $2}' <<<"$out")"
assert_contains "build candidate: staging tag retagged as the candidate" "$(grep '^tag ' "$bc_calls")" " ${bc_tag}:candidate"
assert_absent   "build candidate: the project tag does not move" "$(grep '^tag ' "$bc_calls")" "${bc_tag}:latest"
assert_contains "build candidate: the ID is read from the staging image" "$(grep '^image inspect --format {{.Id}} ' "$bc_calls")" "${bc_tag}:building-"
assert_contains "build candidate: staging tag removed" "$(grep '^rmi ' "$bc_calls")" "rmi --no-prune ${bc_tag}:building-"
bc_seed="$bc_proj/.silo/pi-seed.json"
printf '%s\n' '{"version":1,"settings":{"packages":["npm:previous@1"]},"replaces":[]}' > "$bc_seed"
cp "$bc_seed" "$bc_root/previous-seed"
printf 'sha256:previous - %s:latest\n' "$bc_tag" > "$bc_store"
out="$(BC_STUB_STORE="$bc_store" BC_STUB_TAG_FAIL=1 BC_STUB_OS=fedora bc_build)"; rc=$?
assert_eq "tag failure: build exits 1" "1" "$rc"
assert "tag failure: previous seed restored" cmp -s "$bc_seed" "$bc_root/previous-seed"
bc_manifest="$bc_root/candidate.json"
out="$(SILOAI_BUILD_CANDIDATE=1 BC_MANIFEST="$bc_manifest" BC_STUB_OS=fedora bc_build)"; rc=$?
assert_eq "candidate seed: build exits 0" "0" "$rc"
assert "candidate seed: build leaves the live seed in place" cmp -s "$bc_seed" "$bc_root/previous-seed"
bc_promote() {
  (cd "$bc_proj" && BC_STUB_CALLS="$bc_calls" SILOAI_RUNTIME="$bc_fake/podman" \
    "$REPO/silo" build --promote-candidate "$bc_manifest" "$1" 2>&1)
}
out="$(bc_promote sha256:unverified)"; rc=$?
assert_eq "candidate seed: mismatched ID is refused" "2" "$rc"
assert "candidate seed: mismatch leaves the live seed in place" cmp -s "$bc_seed" "$bc_root/previous-seed"
out="$(bc_promote sha256:staged)"; rc=$?
assert_eq "candidate seed: verified promotion exits 0" "0" "$rc"
assert "candidate seed: verified promotion installs the build seed" cmp -s "$bc_seed" "$bc_ctx/pi/seed.json"

bc_other="$bc_root/other"
mkdir -p "$bc_other"
cp -a "$bc_proj/.silo" "$bc_other/.silo"
out="$(cd "$bc_other" && HOME="$bc_host" "$REPO/silo" build --context-only 2>&1)"; rc=$?
assert_eq "same name and distro: context succeeds" "0" "$rc"
bc_other_id="$(printf '%s' "$(cd "$bc_other" && pwd -P)" | sha256sum | cut -d' ' -f1)"
assert_contains "same name and distro: distinct tree tag" "$out" "image: silo-fixture-$bc_other_id:latest"
assert_absent "same name and distro: first tree tag not reused" "$out" "$bc_tag:latest"
# ticket-166: silo build takes the remote decision from lib/common.sh siloai_podman_remote, as silo browser does
bc_gate() { : > "$bc_calls"; : > "$bc_calls.raw"; (cd "$bc_proj" && PATH="$bc_fake:$PATH" BC_STUB_CALLS="$bc_calls" \
  BC_STUB_LABEL=fedora BC_STUB_OS=fedora env -u GIT_CONFIG_GLOBAL -u SILOAI_PODMAN_REMOTE -u CONTAINER_HOST \
  -u CONTAINER_CONNECTION HOME="$bc_host" SILOAI_RUNTIME=podman "$@" "$REPO/silo" build 2>&1); }
out="$(bc_gate)"; rc=$?
assert_eq       "silo build: local podman exits 0" "0" "$rc"
assert_contains "silo build: local podman builds with mounts.conf injection off" "$(grep ' build ' "$bc_calls.raw")" "--default-mounts-file=/dev/null build "
out="$(bc_gate env CONTAINER_HOST=unix:///nonexistent SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1)"; rc=$?
assert_eq       "silo build: remote podman exits 0" "0" "$rc"
assert_contains "silo build: remote podman still builds" "$(cat "$bc_calls.raw")" "build --pull=never"
assert_absent   "silo build: remote podman gets no local-only flag" "$(cat "$bc_calls.raw")" "--default-mounts-file"
out="$(bc_gate env CONTAINER_HOST=unix:///nonexistent)"; rc=$?
assert_eq       "silo build: an unverifiable remote engine is refused" "2:" "$rc:$(grep ' build ' "$bc_calls.raw")"
assert_contains "silo build: the refusal names the remote check" "$out" "cannot verify the selected podman engine"
out="$(cd "$bc_proj" && env -u GIT_CONFIG_GLOBAL -u SILOAI_PODMAN_REMOTE CONTAINER_HOST=unix:///nonexistent HOME="$bc_host" \
  SILOAI_RUNTIME=podman "$REPO/silo" build --context-only 2>&1)"; rc=$?
assert_eq       "silo build --context-only: no remote check, as it runs no podman" "0" "$rc"
# WHY: a successful build writes .silo/pi-seed.json; the seed-merge checks below expect to place it themselves.
rm -f "$bc_proj/.silo/pi-seed.json"

mkdir -p "$bc_proj/w"
# WHY: the launch stub can return another tree's label even when the derived tag exists.
bc_launch() { (cd "$bc_proj/w" && PATH="$bc_fake:$PATH" env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE SILOAI_PODMAN_REMOTE=0 BC_STUB_TREE="$bc_tree_id" HOME="$bc_host" "$@" "$REPO/run.sh" bash -c true </dev/null 2>&1); }
out="$(bc_launch env BC_STUB_LABEL=debian)"; rc=$?
assert_eq       "launch: conflicting distro label exits 2" "2" "$rc"
assert_contains "launch: conflicting distro label message" "$out" "${bc_tag}:latest was built on debian, but silo.yaml selects distro: fedora; run: silo build"
out="$(bc_launch env BC_STUB_LABEL=fedora)"; rc=$?
assert_eq       "launch: matching distro label exits 0" "0" "$rc"
assert_absent   "launch: matching distro label is silent" "$out" "distro"
out="$(bc_launch env BC_STUB_LABEL=fedora BC_STUB_TREE="$bc_other_id")"; rc=$?
assert_eq       "launch: another tree's label exits 2" "2" "$rc"
assert_contains "launch: another tree's label names the rebuild" "$out" "is not bound to this tree; run: silo build"
out="$(bc_launch env BC_STUB_LABEL=fedora BC_STUB_TREE='')"; rc=$?
assert_eq       "launch: missing tree label exits 2" "2" "$rc"
out="$(bc_launch env BC_STUB_LABEL=fedora BC_STUB_TREE="$bc_other_id" SILOAI_IMAGE=silo-explicit:latest)"; rc=$?
assert_eq       "launch: explicit image bypasses managed label checks" "0" "$rc"
out="$(cd "$bc_proj/w" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE HOME="$bc_host" "$REPO/run.sh" claude 2>&1)"
assert_absent   "launch: dry run does not check the label" "$out" "built on"
if have_cmd podman; then
  out="$(cd "$bc_proj/w" && env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE HOME="$bc_host" "$REPO/run.sh" claude </dev/null 2>&1)"; rc=$?
  assert_eq       "unbuilt derived image: exit 2" "2" "$rc"
  assert_contains "unbuilt derived image: points at silo build" "$out" "run: silo build"
fi
assert_contains "dryrun: derived image used" \
  "$(cd "$bc_proj/w" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE HOME="$bc_host" "$REPO/run.sh" claude 2>&1)" \
  " ${bc_tag}:latest claude"

# launch-time seed merge: baseline applied once per seed digest, user edits and auth.json kept
bc_seed_home="$bc_proj/.silo-home/.pi/agent"
mkdir -p "$bc_seed_home"; chmod 700 "$bc_proj/.silo-home"
echo '{"packages": ["npm:mine@1.0.0", "npm:pi-btw@0.1.0"], "theme": "dark"}' > "$bc_seed_home/settings.json"
echo '{"fake": "auth"}' > "$bc_seed_home/auth.json"
auth_sum="$(sha256sum < "$bc_seed_home/auth.json")"
cp "$bc_ctx/pi/seed.json" "$bc_proj/.silo/pi-seed.json"
"$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" >/dev/null 2>&1
assert_eq "seed: user package kept, baseline replaces same identity" \
  "npm:mine@1.0.0 /opt/pi-acp-harness npm:pi-btw@0.8.1 npm:@tinfoilsh/pi-provider@0.1.2" \
  "$(jq -r '.packages | join(" ")' "$bc_seed_home/settings.json")"
assert_eq "seed: unrelated setting kept" "dark" "$(jq -r .theme "$bc_seed_home/settings.json")"
assert_eq "seed: acp merged" "claude-agent-acp" "$(jq -r .acp.agents.claude.command "$bc_seed_home/settings.json")"
assert_eq "seed: default agy ACP agent merged" "agy" "$(jq -r .acp.agents.agy.command "$bc_seed_home/settings.json")"
assert_eq "seed: default vibe ACP agent merged" "vibe-acp" "$(jq -r .acp.agents.vibe.command "$bc_seed_home/settings.json")"
jq '.acp.agents.agy = {"name": "Custom Agy", "command": "/opt/custom-agy", "args": ["acp"]}' \
  "$bc_pis" > "$bc_root/s-agy" \
  && cp "$bc_pis" "$bc_root/s-agy.orig" \
  && cat "$bc_root/s-agy" > "$bc_pis"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq "context: custom agy entry preserved" "0:/opt/custom-agy" \
  "$rc:$(jq -r .settings.acp.agents.agy.command "$bc_ctx/pi/seed.json")"
cat "$bc_root/s-agy.orig" > "$bc_pis"
jq '.acp.agents.vibe = {"name": "Custom Vibe", "command": "/opt/custom-vibe", "args": ["--x"]}' \
  "$bc_pis" > "$bc_root/s-vibe" \
  && cp "$bc_pis" "$bc_root/s-vibe.orig" \
  && cat "$bc_root/s-vibe" > "$bc_pis"
out="$(bc_silo build --context-only)"; rc=$?
assert_eq "context: custom vibe entry preserved" "0:/opt/custom-vibe:null" \
  "$rc:$(jq -r '.settings.acp.agents.vibe | "\(.command):\(.env.VIBE_DEFAULT_AGENT)"' "$bc_ctx/pi/seed.json")"
cat "$bc_root/s-vibe.orig" > "$bc_pis"
jq '.packages = ["npm:mine@1.0.0"] | .edited = true' "$bc_seed_home/settings.json" > "$bc_root/s" && cat "$bc_root/s" > "$bc_seed_home/settings.json"
"$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" >/dev/null 2>&1
assert_eq "seed: same digest leaves edits alone" "npm:mine@1.0.0 true" \
  "$(jq -r '(.packages | join(" ")) + " " + (.edited | tostring)' "$bc_seed_home/settings.json")"
assert_eq "seed: auth.json byte-identical" "$auth_sum" "$(sha256sum < "$bc_seed_home/auth.json")"

cp "$bc_pis" "$bc_root/s-dup.orig"
# ticket-153: duplicate identities in the baseline settings are refused before the build, across spellings
jq '.packages += ["git:github.com/R-Dson/pi-acp-provider@deadbeef", "https://github.com/R-Dson/pi-acp-provider.git"]' \
  "$bc_root/s-dup.orig" > "$bc_pis"
out="$(bc_silo build --context-only 2>&1)"; rc=$?
assert_eq       "duplicate git package in pi settings: exit 2" "2" "$rc"
assert_contains "duplicate git package in pi settings: names the file and identity" "$out" \
  "~/$bc_pis_rel lists duplicate package 'git:github.com/R-Dson/pi-acp-provider'"
for bad in 'null' '{"source": 1}' '{"extensions": []}'; do
  jq --argjson bad "$bad" '.packages += [$bad]' "$bc_root/s-dup.orig" > "$bc_pis"
  out="$(bc_silo build --context-only 2>&1)"; rc=$?
  assert_eq       "malformed pi package $bad: exit 2" "2" "$rc"
  assert_contains "malformed pi package $bad: explains" "$out" "neither a string nor an object"
done
jq '.packages += ["git:foo/u/r"]' "$bc_root/s-dup.orig" > "$bc_pis"
out="$(bc_silo build --context-only 2>&1)"; rc=$?
assert_eq "unparseable git source refused" "2:1" "$rc:$(grep -c 'not a git source pi can install' <<<"$out")"

# ticket-153: git packages go into git-packages.json and the seed points at the baked checkouts, keeping filters
jq '.packages += [{"source": "git:github.com/u/filtered.git@feature/x", "extensions": ["a"]}, "https://github.com/u/plain@DEADBEEF"]' \
  "$bc_root/s-dup.orig" > "$bc_pis"
out="$(bc_silo build --context-only 2>&1)"; rc=$?
cat "$bc_root/s-dup.orig" > "$bc_pis"
assert_eq "git manifest: context built" "0" "$rc"
assert_eq "git manifest: spec, dir and ref per git package" \
  'git:github.com/u/filtered.git@feature/x|github.com/u/filtered|feature/x https://github.com/u/plain@DEADBEEF|github.com/u/plain|DEADBEEF' \
  "$(jq -r '[.[] | "\(.spec)|\(.dir)|\(.ref)"] | join(" ")' "$bc_ctx/pi/git-packages.json")"
assert_eq "git seed: baked checkout path with filters kept" \
  '{"source":"/opt/pi-agent/git/github.com/u/filtered","extensions":["a"]} "/opt/pi-agent/git/github.com/u/plain"' \
  "$(jq -c '.settings.packages[-2:][]' "$bc_ctx/pi/seed.json" | paste -sd' ')"
assert_eq "git seed: remote specs listed in replaces" "2" \
  "$(jq '[.replaces[] | select(. == "git:github.com/u/filtered.git@feature/x" or . == "https://github.com/u/plain@DEADBEEF")] | length' "$bc_ctx/pi/seed.json")"
assert_eq "harness slot: local harness stays managed, not in replaces" "0" \
  "$(jq '[.replaces[] | select(. == "/opt/pi-acp-harness")] | length' "$bc_ctx/pi/seed.json")"
assert "git manifest: listed in build-info" jq -e '.files["pi/git-packages.json"]' "$bc_ctx/build-info.json"
assert_eq "install copy: setup-private-pi gets source strings only" "true" \
  "$(jq '[.packages[] | type == "string"] | all' "$bc_ctx/pi/${bc_pis_rel#.config/}")"
assert_eq "install copy: hashed as written" "$(sha256sum < "$bc_ctx/pi/${bc_pis_rel#.config/}" | cut -d' ' -f1)" \
  "$(jq -r --arg k "pi/${bc_pis_rel#.config/}" '.files[$k]' "$bc_ctx/build-info.json")"

# WHY (ticket-203): with no local harness the seed lists the harness slot in replaces, so a stale entry is dropped
jq '.packages |= map(select((if type == "string" then . else .source end) | startswith("~/") | not))' \
  "$bc_root/s-dup.orig" > "$bc_pis"
out="$(bc_silo build --context-only 2>&1)"; rc=$?
cat "$bc_root/s-dup.orig" > "$bc_pis"
assert_eq "harness slot: no-local-harness context built" "0" "$rc"
assert_eq "harness slot: seed has no harness package" "0" \
  "$(jq '[.settings.packages[] | select(. == "/opt/pi-acp-harness")] | length' "$bc_ctx/pi/seed.json")"
assert_eq "harness slot: seed replaces names /opt/pi-acp-harness" "1" \
  "$(jq '[.replaces[] | select(. == "/opt/pi-acp-harness")] | length' "$bc_ctx/pi/seed.json")"
bc_slot_home="$bc_proj/.silo-home/.pi/agent"
mkdir -p "$bc_slot_home"; chmod 700 "$bc_proj/.silo-home"
echo '{"packages": ["npm:mine@1.0.0", "/opt/pi-acp-harness"]}' > "$bc_slot_home/settings.json"
rm -f "$bc_proj/.silo/pi-seed.applied"
cp "$bc_ctx/pi/seed.json" "$bc_proj/.silo/pi-seed.json"
"$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" >/dev/null 2>&1
assert_eq "harness slot: stale entry dropped, user package kept" "0:1" \
  "$(jq '[.packages[] | select(. == "/opt/pi-acp-harness")] | length' "$bc_slot_home/settings.json"):$(jq '[.packages[] | select(. == "npm:mine@1.0.0")] | length' "$bc_slot_home/settings.json")"
rm -f "$bc_proj/.silo/pi-seed.json" "$bc_proj/.silo/pi-seed.applied"
out="$(bc_silo build --context-only 2>&1)"

jq '.packages += ["git:github.com/u/r@-x"]' "$bc_root/s-dup.orig" > "$bc_pis"
out="$(bc_silo build --context-only 2>&1)"; rc=$?
cat "$bc_root/s-dup.orig" > "$bc_pis"
assert_eq "pi git parser: option-like ref refused" "2:1" "$rc:$(grep -c 'not a git source pi can install' <<<"$out")"
jq '.packages += ["git:example.org/a/b@v1", "git:example.org/a//b"]' "$bc_root/s-dup.orig" > "$bc_pis"
out="$(bc_silo build --context-only 2>&1)"; rc=$?
cat "$bc_root/s-dup.orig" > "$bc_pis"
assert_eq       "git checkout dir collision: exit 2" "2" "$rc"
assert_contains "git checkout dir collision: names the file, both specs and the directory" "$out" \
  "~/$bc_pis_rel lists packages 'git:example.org/a/b@v1' and 'git:example.org/a//b' that pi checks out to the same directory /opt/pi-agent/git/example.org/a/b"
for pin in 'v1~1' ':/msg' 'HEAD~2'; do
  jq --arg s "git:github.com/u/r@$pin" '.packages += [$s]' "$bc_root/s-dup.orig" > "$bc_pis"
  out="$(bc_silo build --context-only 2>&1)"; rc=$?
  assert_eq "relative revision pin $pin refused at build" "2:1" \
    "$rc:$(grep -c 'relative revisions are not supported' <<<"$out")"
done
cat "$bc_root/s-dup.orig" > "$bc_pis"
jq '.packages += ["git:example.org/a/./b"]' "$bc_root/s-dup.orig" > "$bc_pis"
out="$(bc_silo build --context-only 2>&1)"; rc=$?
cat "$bc_root/s-dup.orig" > "$bc_pis"
assert_eq "git manifest: pi match key and canonical checkout dir kept apart" \
  "0:git:example.org/a/./b|example.org/a/b|/opt/pi-agent/git/example.org/a/b" \
  "$rc:$(jq -r '.[-1] | "\(.key)|\(.dir)"' "$bc_ctx/pi/git-packages.json")|$(jq -r '.settings.packages[-1]' "$bc_ctx/pi/seed.json")"

# ticket-153: silo-install-pi verifies each manifest entry against the checkout pi cloned (offline, stub installer)
bc_pi="$bc_root/pi-install"
bc_pi_src_settings="$bc_pi/src/${bc_pis_rel#.config/}"
mkdir -p "$(dirname "$bc_pi_src_settings")" "$bc_pi/agent/git/github.com/u" "$bc_pi/bin" "$bc_pi/tmp"
echo '{"packages": []}' > "$bc_pi_src_settings"
printf '#!/bin/sh\nexit 0\n' > "$bc_pi/bin/setup-private-pi"; chmod 755 "$bc_pi/bin/setup-private-pi"
bc_pg() { git -C "$1" -c user.name=t -c user.email=t@example.invalid "${@:2}" >/dev/null 2>&1; }
bc_r="$bc_pi/agent/git/github.com/u/r"
mkdir -p "$bc_r" && git -C "$bc_r" init -q && echo '{"name": "r"}' > "$bc_r/package.json"
bc_pg "$bc_r" add package.json && bc_pg "$bc_r" commit -m one && bc_pg "$bc_r" tag v0
echo 2 > "$bc_r/two" && bc_pg "$bc_r" add two && bc_pg "$bc_r" commit -m two
bc_pg "$bc_r" tag v1 && bc_pg "$bc_r" branch feature/x
bc_sha="$(git -C "$bc_r" rev-parse HEAD)"
git -C "$bc_r" update-ref refs/remotes/origin/main HEAD
git -C "$bc_r" update-ref refs/remotes/origin/old v0
mkdir -p "$bc_pi/agent/git/github.com/u/nopkg" && git -C "$bc_pi/agent/git/github.com/u/nopkg" init -q
git -C "$bc_pi/agent/git" init -q && mkdir -p "$bc_pi/agent/git/github.com/u/nested" \
  && echo '{}' > "$bc_pi/agent/git/github.com/u/nested/package.json"
ln -s r "$bc_pi/agent/git/github.com/u/link"
bc_install() {
  local spec ref key dir
  local entries=()
  for spec in "$@"; do
    ref=""
    case "$spec" in
      *@*) ref="${spec##*@}" ;;
    esac
    key="${spec%@"$ref"}"
    key="${key#git:}"
    key="${key#https://}"
    key="${key#git@}"
    key="${key/:/\/}"
    key="${key%.git}"
    dir="${key//\/\//\/}"
    entries+=("$(jq -cn --arg spec "$spec" --arg ref "$ref" --arg key "git:$key" --arg dir "$dir" '{spec:$spec,key:$key,dir:$dir,ref:$ref}')")
  done
  printf '%s\n' "${entries[@]}" | jq -s . > "$bc_pi/src/git-packages.json"
  bc_run_install
}
bc_run_install() {
  env SILO_PI_SRC="$bc_pi/src" SILO_PI_AGENT_DIR="${BC_PI_AGENT:-$bc_pi/agent}" TMPDIR="$bc_pi/tmp" \
    SILO_PI_GIT_PARSER="${BC_PI_PARSER:-$bc_pi/no-parser.js}" PATH="$bc_pi/bin:$PATH" \
    bash "$REPO/lib/silo-install-pi.sh" 2>&1
}
# WHY: the probe is staged at ~/.local/libexec/pi-private/ for setup-private-pi (stub records what it sees)
mkdir -p "$bc_pi/src/libexec/pi-private"
echo 'console.log("[]");' > "$bc_pi/src/libexec/pi-private/pi-builtin-tools.ts"
cat > "$bc_pi/bin/setup-private-pi" <<'STUB'
#!/bin/sh
[ -f "$HOME/.local/libexec/pi-private/pi-builtin-tools.ts" ] && echo "probe staged"
exit 0
STUB
out="$(bc_install)"; rc=$?
assert_eq "install-pi: probe visible to setup-private-pi in the scratch home" "0:probe staged" "$rc:$out"
assert_eq "install-pi: scratch home with probe removed" "" "$(ls -A "$bc_pi/tmp")"
rm -r "$bc_pi/src/libexec"
out="$(bc_install)"; rc=$?
assert_eq "install-pi: no probe is fine" "0:" "$rc:$out"
printf '#!/bin/sh\nexit 0\n' > "$bc_pi/bin/setup-private-pi"
out="$(bc_install git:github.com/u/r.git git:github.com/u/r@feature/x "https://github.com/u/r@${bc_sha^^}" \
  "git:git@github.com:u/r@v1" "git:github.com/u/r@${bc_sha:0:7}" "git:github.com/u/r@origin/main")"; rc=$?
assert_eq "install-pi: .git, slash branch, https, scp, tag, SHA and origin/main pins verify" "0:" "$rc:$out"
assert_eq "install-pi: scratch home removed" "" "$(ls -A "$bc_pi/tmp")"
out="$(bc_install git:github.com/u/r@origin/old)"; rc=$?
assert_eq "install-pi: remote-tracking pin on another commit fails" "1:1" "$rc:$(grep -c 'expected origin/old' <<<"$out")"
mkdir -p "$bc_pi/keep" && touch "$bc_pi/keep/file"
out="$(SILO_PI_HOME="$bc_pi/keep" HOME="$bc_pi/keep" bc_install git:github.com/u/r)"; rc=$?
assert_eq "install-pi: an inherited HOME is never removed" "0:present" "$rc:$(test -f "$bc_pi/keep/file" && echo present)"
printf 'export function parseGitUrl() { return { host: "other.org", path: "u/r", ref: "" }; }\n' > "$bc_pi/parser.mjs"
out="$(BC_PI_PARSER="$bc_pi/parser.mjs" bc_install git:github.com/u/r)"; rc=$?
assert_eq       "install-pi: pi's parser disagreeing with the manifest fails" "1" "$rc"
assert_contains "install-pi: parser disagreement explains" "$out" \
  "pi parses git:other.org/u/r in other.org/u/r@, silo build expected git:github.com/u/r in github.com/u/r@"
printf 'export function parseGitUrl() { return { host: "github.com", path: "u/r", ref: "" }; }\n' > "$bc_pi/parser.mjs"
out="$(BC_PI_PARSER="$bc_pi/parser.mjs" bc_install git:github.com/u/r)"; rc=$?
assert_eq "install-pi: pi's parser agreeing passes" "0" "$rc"
printf 'export function parseGitUrl() { return { host: "github.com", path: "u//r", ref: "" }; }\n' > "$bc_pi/parser.mjs"
out="$(BC_PI_PARSER="$bc_pi/parser.mjs" bc_install git:github.com/u//r)"; rc=$?
assert_eq "install-pi: pi's key u//r and canonical checkout u/r agree with the manifest" "0:" "$rc:$out"
mkdir -p "$bc_pi/agent2" "$bc_pi/elsewhere" && ln -s ../agent/git "$bc_pi/agent2/git"
out="$(BC_PI_AGENT="$bc_pi/agent2" bc_install git:github.com/u/r)"; rc=$?
assert_eq "install-pi: a git root resolving elsewhere fails" "1:1" "$rc:$(grep -c 'resolves elsewhere' <<<"$out")"
ln -s agent "$bc_pi/agent-link"
out="$(BC_PI_AGENT="$bc_pi/agent-link" bc_install git:github.com/u/r)"; rc=$?
assert_eq "install-pi: a symlinked agent dir fails" "1:1" "$rc:$(grep -c 'not a canonical path' <<<"$out")"
out="$(bc_install git:github.com/u/missing)"; rc=$?
assert_eq       "install-pi: missing checkout fails" "1" "$rc"
assert_contains "install-pi: missing checkout explains" "$out" "git:github.com/u/missing: was not installed"
out="$(bc_install git:github.com/u/nopkg)"; rc=$?
assert_eq "install-pi: missing package.json fails" "1:1" "$rc:$(grep -c 'package.json missing' <<<"$out")"
bc_old="$(git -C "$bc_r" rev-parse v0)"
out="$(bc_install "git:github.com/u/r@${bc_old:0:7}")"; rc=$?
assert_eq "install-pi: SHA mismatch fails" "1:1" "$rc:$(grep -c "checked out $bc_sha, expected ${bc_old:0:7}" <<<"$out")"
out="$(bc_install git:github.com/u/r@0000000)"; rc=$?
assert_eq "install-pi: unknown SHA fails" "1:1" "$rc:$(grep -c 'ref 0000000 not found' <<<"$out")"
out="$(bc_install git:github.com/u/r@v0)"; rc=$?
assert_eq "install-pi: tag on another commit fails" "1:1" "$rc:$(grep -c 'expected v0' <<<"$out")"
out="$(bc_install git:github.com/u/r@1234567-rc)"; rc=$?
assert_eq "install-pi: hex-prefixed missing tag is not a SHA prefix" "1:1" "$rc:$(grep -c 'ref 1234567-rc not found' <<<"$out")"
out="$(bc_install "git:github.com/u/r@${bc_sha^^}")"; rc=$?
assert_eq "install-pi: uppercase SHA pin verifies" "0" "$rc"
bc_short="${bc_sha:0:7}"
out="$(bc_install "git:github.com/u/r@${bc_short^^}")"; rc=$?
assert_eq "install-pi: uppercase short SHA prefix of HEAD verifies" "0:" "$rc:$out"
bc_hex_tag="$( [ "${bc_sha:0:7}" = abcdef0 ] && echo abcdef1 || echo abcdef0)"
bc_pg "$bc_r" tag "$bc_hex_tag"
out="$(bc_install "git:github.com/u/r@$bc_hex_tag")"; rc=$?
assert_eq "install-pi: hex-looking tag on HEAD still resolves as a name" "0:" "$rc:$out"
out="$(bc_install 'git:github.com/u/r@v1~0')"; rc=$?
assert_eq "install-pi: relative revision refused even when it resolves to HEAD" "1:1" \
  "$rc:$(grep -c 'pin v1~0 is not a commit SHA or a branch, tag or remote-tracking ref name' <<<"$out")"
out="$(bc_install git:github.com/u/nested)"; rc=$?
assert_eq "install-pi: directory inside a parent repo fails" "1:1" "$rc:$(grep -c 'not the root of its own git checkout' <<<"$out")"
out="$(bc_install git:github.com/u/link)"; rc=$?
assert_eq "install-pi: symlinked checkout fails" "1:1" "$rc:$(grep -c 'is a symlink' <<<"$out")"
rm -f "$bc_pi/src/git-packages.json"
out="$(bc_run_install)"; rc=$?
assert_eq "install-pi: no manifest is a no-op for git" "0" "$rc"

# ticket-205: a pre-installed global package is replaced by the link, never nested into
bc_gm="$bc_pi/global"
echo '{"packages": ["npm:@scope/pkg@1.0.0", "npm:plain@2", "npm:fresh"]}' > "$bc_pi_src_settings"
for bc_n in @scope/pkg plain fresh; do
  mkdir -p "$bc_pi/agent/npm/node_modules/$bc_n"; echo "{\"name\": \"$bc_n\"}" > "$bc_pi/agent/npm/node_modules/$bc_n/package.json"
done
mkdir -p "$bc_gm/@scope/pkg" "$bc_gm/plain" "$bc_gm/other"
echo broken > "$bc_gm/@scope/pkg/package.json"; echo broken > "$bc_gm/plain/package.json"; echo keep > "$bc_gm/other/package.json"
out="$(SILO_PI_GLOBAL_MODULES="$bc_gm" bc_run_install)"; rc=$?
assert_eq "install-pi: pre-installed scoped dir becomes a link to the agent copy" \
  "0:$bc_pi/agent/npm/node_modules/@scope/pkg" "$rc:$(readlink "$bc_gm/@scope/pkg")"
assert_eq "install-pi: no nested link in the scoped package" "absent" "$(test -e "$bc_gm/@scope/pkg/pkg" -o -L "$bc_gm/@scope/pkg/pkg" && echo present || echo absent)"
assert_eq "install-pi: pre-installed unscoped dir becomes a link" "$bc_pi/agent/npm/node_modules/plain" "$(readlink "$bc_gm/plain")"
assert_eq "install-pi: unscoped package has no nested link" "absent" "$(test -L "$bc_pi/agent/npm/node_modules/plain/plain" && echo present || echo absent)"
assert_eq "install-pi: package absent from global is linked" "$bc_pi/agent/npm/node_modules/fresh" "$(readlink "$bc_gm/fresh")"
assert_eq "install-pi: unrelated global package untouched" "keep" "$(cat "$bc_gm/other/package.json")"
out="$(SILO_PI_GLOBAL_MODULES="$bc_gm" bc_run_install)"; rc=$?
assert_eq "install-pi: a second run keeps links and creates no nested link" "0:$bc_pi/agent/npm/node_modules/plain:absent" \
  "$rc:$(readlink "$bc_gm/plain"):$(test -L "$bc_pi/agent/npm/node_modules/plain/plain" && echo present || echo absent)"
echo '{"packages": ["npm:../escape@1"]}' > "$bc_pi_src_settings"
mkdir -p "$bc_pi/agent/npm/node_modules/../escape"; echo '{}' > "$bc_pi/agent/npm/node_modules/../escape/package.json"
out="$(SILO_PI_GLOBAL_MODULES="$bc_gm" bc_run_install)"; rc=$?
assert_eq "install-pi: a traversal package name is refused" "1:1" "$rc:$(grep -c 'not a valid npm package name' <<<"$out")"
echo '{"packages": []}' > "$bc_pi_src_settings"

# ticket-153: seed reconciliation matches full identities only, keeps the first user entry, removes
# packages a rebuild retired, and backs the previous settings up byte for byte
echo '{"packages": ["npm:mine@1.0.0", {"source": "npm:filtered@1", "extensions": ["x"]}, "npm:filtered@2",
  "git:github.com/me/pi-acp-provider", "git:github.com/sirmacik/pi-acp-provider@f98b1beb",
  "git:https://github.com/R-Dson/pi-acp-provider.git@deadbeef", "npm:retired@1"]}' > "$bc_seed_home/settings.json"
bc_provider=/opt/pi-agent/git/github.com/R-Dson/pi-acp-provider
jq -n --arg p "$bc_provider" '{version: 1, settings: {packages: ["npm:retired@1", "npm:edited@1", $p]},
  replaces: ["git:github.com/R-Dson/pi-acp-provider"]}' > "$bc_proj/.silo/pi-seed.json"
"$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" >/dev/null 2>&1
assert_eq "seed: same-identity spelling replaced, same-basename repos and filters kept" \
  "npm:mine@1.0.0 npm:filtered@1 git:github.com/me/pi-acp-provider git:github.com/sirmacik/pi-acp-provider@f98b1beb npm:retired@1 npm:edited@1 $bc_provider" \
  "$(jq -r '[.packages[] | if type == "string" then . else .source end] | join(" ")' "$bc_seed_home/settings.json")"
assert_eq "seed: first duplicate keeps its filter object" '["x"]' \
  "$(jq -c '.packages[1].extensions' "$bc_seed_home/settings.json")"
assert_eq "seed: state is versioned and records managed packages" "2 3" \
  "$(jq -r '"\(.version) \(.managed | length)"' "$bc_proj/.silo/pi-seed.applied")"
jq '.packages |= map(if . == "npm:edited@1" then "npm:edited@2" else . end)' "$bc_seed_home/settings.json" > "$bc_root/s" \
  && cat "$bc_root/s" > "$bc_seed_home/settings.json"
cp "$bc_seed_home/settings.json" "$bc_root/s-before"
jq -n --arg p "$bc_provider" '{version: 1, settings: {packages: [$p]},
  replaces: ["git:github.com/R-Dson/pi-acp-provider", "git:github.com/sirmacik/pi-acp-provider"]}' > "$bc_proj/.silo/pi-seed.json"
"$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" >/dev/null 2>&1
assert_eq "seed: retired managed package removed, explicit replaces applied, user edit kept" \
  "npm:mine@1.0.0 npm:filtered@1 git:github.com/me/pi-acp-provider npm:edited@2 $bc_provider" \
  "$(jq -r '[.packages[] | if type == "string" then . else .source end] | join(" ")' "$bc_seed_home/settings.json")"
assert "seed: backup is byte-identical to the previous settings" cmp -s "$bc_root/s-before" "$bc_seed_home/settings.json.bak"
assert_eq "seed: backup written at mode 600" "600" "$(stat -c %a "$bc_seed_home/settings.json.bak" 2>/dev/null)"

# ticket-153: a version-1 state (bare digest) migrates once through the deduplicating merge
echo '{"packages": ["npm:dup@1", "npm:dup@2"]}' > "$bc_seed_home/settings.json"
sha256sum < "$bc_proj/.silo/pi-seed.json" | cut -d' ' -f1 > "$bc_proj/.silo/pi-seed.applied"
"$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" >/dev/null 2>&1
assert_eq "seed: v1 state migrated and duplicates collapsed" "npm:dup@1 $bc_provider|2" \
  "$(jq -r '.packages | join(" ")' "$bc_seed_home/settings.json")|$(jq -r .version "$bc_proj/.silo/pi-seed.applied")"
jq '.packages += ["npm:dup@2"]' "$bc_seed_home/settings.json" > "$bc_root/s" && cat "$bc_root/s" > "$bc_seed_home/settings.json"
"$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" >/dev/null 2>&1
assert_eq "seed: migrated state keeps the same-digest fast path" "npm:dup@1 $bc_provider npm:dup@2" \
  "$(jq -r '.packages | join(" ")' "$bc_seed_home/settings.json")"

# ticket-153: a snapshot that overwrites the pi settings invalidates the applied seed
echo '{"packages": ["npm:snap@1"]}' > "$bc_host/dotfiles-common/pi-settings.json"
ln -sfn ../../dotfiles-common/pi-settings.json "$bc_host/.pi/agent/settings.json"
cp "$bc_proj/.silo/silo.yaml" "$bc_root/yaml.orig"
sed 's|^  paths: \[\]$|  paths: [~/.pi/agent/settings.json]|' "$bc_root/yaml.orig" > "$bc_proj/.silo/silo.yaml"
out="$(bc_silo home sync)"; rc=$?
cat "$bc_root/yaml.orig" > "$bc_proj/.silo/silo.yaml"; rm -f "$bc_host/.pi/agent/settings.json"
assert_eq "snapshot: pi settings synced" "0:npm:snap@1" "$rc:$(jq -r '.packages | join(" ")' "$bc_seed_home/settings.json")"
assert "snapshot: applied seed state invalidated" test ! -e "$bc_proj/.silo/pi-seed.applied"
"$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" >/dev/null 2>&1
assert_eq "snapshot: next launch merges the seed again" "npm:snap@1 $bc_provider" \
  "$(jq -r '.packages | join(" ")' "$bc_seed_home/settings.json")"

# ticket-153: a rebuild that stops emitting a seed removes the packages the last seed added, once
jq '.packages += ["npm:later@1"]' "$bc_seed_home/settings.json" > "$bc_root/s" && cat "$bc_root/s" > "$bc_seed_home/settings.json"
cp "$bc_seed_home/settings.json" "$bc_root/s-before"
rm -f "$bc_proj/.silo/pi-seed.json"
out="$("$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" 2>&1)"
assert_contains "no seed: retirement reported" "$out" "removed the retired pi baseline packages"
assert "no seed: previous settings backed up" cmp -s "$bc_root/s-before" "$bc_seed_home/settings.json.bak"
assert_eq "no seed: retired baseline package removed, user packages kept" "npm:snap@1 npm:later@1" \
  "$(jq -r '.packages | join(" ")' "$bc_seed_home/settings.json")"
assert "no seed: applied state dropped" test ! -e "$bc_proj/.silo/pi-seed.applied"
jq '.packages += ["npm:after@1"]' "$bc_seed_home/settings.json" > "$bc_root/s" && cat "$bc_root/s" > "$bc_seed_home/settings.json"
"$REPO/dist/silo-core" project_home prepare --tree "$bc_proj" >/dev/null 2>&1
assert_eq "no seed: later launches leave the settings alone" "npm:snap@1 npm:later@1 npm:after@1" \
  "$(jq -r '.packages | join(" ")' "$bc_seed_home/settings.json")"

# WHY: test/37 scans the real image but needs an 8 GB export; the content binding of the allowlist
# is proven here on small fake layers.
assert "image secret scan: allowlist exceptions bind to reviewed content" \
  python3 "$REPO/test/image-secret-scan-test.py"

# ticket-195: a launch from a directory below the tree names the owning .silo tree; on a terminal it
# offers the build `silo build` would run. The wrapper hides the derived tag until a build succeeded.
bc_offer_bin="$bc_root/offerbin"; mkdir -p "$bc_offer_bin"
cat > "$bc_offer_bin/podman" <<EOF
#!/bin/sh
case "\$*" in *"image inspect"*"${bc_tag}:latest") [ -e "$bc_root/offer-built" ] || exit 125 ;; esac
"$bc_fake/podman" "\$@" || exit \$?
case "\$*" in *" build "*|build\ *) : > "$bc_root/offer-built" ;; esac
exit 0
EOF
chmod +x "$bc_offer_bin/podman"
bc_offer_env=( env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE -u SILOAI_NO_BUILD_PROMPT -u GIT_CONFIG_GLOBAL "PATH=$bc_offer_bin:$PATH"
  SILOAI_PODMAN_REMOTE=0 SILOAI_RUNTIME=podman BC_STUB_LABEL=fedora BC_STUB_OS=fedora "BC_STUB_TREE=$bc_tree_id" "HOME=$bc_host" "BC_STUB_CALLS=$bc_calls" )
bc_offer_reset() { : > "$bc_calls"; : > "$bc_calls.raw"; rm -f "$bc_root/offer-built"; }
bc_offer_pipe() { bc_offer_reset; (cd "$bc_proj/w" && "${bc_offer_env[@]}" "$@" "$REPO/run.sh" bash -c true </dev/null 2>&1); }
out="$(bc_offer_pipe)"; rc=$?
assert_eq       "offer: no terminal exits 2" "2" "$rc"
assert_contains "offer: no terminal keeps the hint" "$out" "is not built; run: silo build (from $bc_proj or below)"
assert_contains "offer: no terminal names the owning tree" "$out" "belongs to the project config at $bc_proj/.silo"
assert_absent   "offer: no terminal never asks" "$out" "Build it now?"
assert_eq       "offer: no terminal builds nothing" "" "$(grep '^build ' "$bc_calls")"
out="$(bc_offer_pipe SILOAI_DRYRUN=1)"
assert_absent   "offer: dry run neither asks nor complains" "$out" "Build it now?"
assert_eq       "offer: dry run builds nothing" "" "$(grep '^build ' "$bc_calls")"
bc_tty() { bc_offer_reset; python3 "$T_HERE/pty_run.py" --cwd "$bc_proj/w" --timeout 120 "$@" -- "${bc_offer_env[@]}" "$REPO/run.sh" bash -c true; }
out="$(bc_tty --expect "Build it now?" --send n)"; rc=$?
assert_eq       "offer: answer no exits 2" "2" "$rc"
assert_contains "offer: answer no names the tree" "$out" "belongs to the project config at $bc_proj/.silo"
assert_contains "offer: answer no asks" "$out" "Build it now? [Y/n]"
assert_eq       "offer: answer no builds nothing" "" "$(grep '^build ' "$bc_calls")"
out="$(bc_tty --expect "Build it now?" --send "")"; rc=$?
assert_eq       "offer: empty answer exits 0" "0" "$rc"
assert_contains "offer: empty answer builds the tree image" "$(grep '^build ' "$bc_calls")" "-t ${bc_tag}:building-"
out="$(bc_tty --expect "Build it now?" --send y)"; rc=$?
assert_eq       "offer: answer yes exits 0" "0" "$rc"
assert_contains "offer: answer yes builds" "$(grep '^build ' "$bc_calls")" "-t ${bc_tag}:building-"
assert_contains "offer: answer yes launches the original argv" "$(grep '^run ' "$bc_calls")" "bash -c true"
out="$(bc_tty --eof)"; rc=$?
assert_eq       "offer: EOF exits 2" "2" "$rc"
assert_eq       "offer: EOF builds nothing" "" "$(grep '^build ' "$bc_calls")"
bc_offer_env+=( BC_STUB_BUILD_FAIL=1 )
out="$(bc_tty --expect "Build it now?" --send y)"; rc=$?
assert "offer: a failed build exits non-zero" test "$rc" -ne 0
assert_eq       "offer: a failed build does not launch" "" "$(grep '^run ' "$bc_calls")"
unset 'bc_offer_env[-1]'; bc_offer_env+=( SILOAI_NO_BUILD_PROMPT=1 )
out="$(bc_tty --eof)"; rc=$?
assert_eq       "offer: SILOAI_NO_BUILD_PROMPT=1 exits 2" "2" "$rc"
assert_absent   "offer: SILOAI_NO_BUILD_PROMPT=1 never asks" "$out" "Build it now?"

if [ "$bc_test_standalone" = 1 ]; then
  t_summary
  exit $?
fi
