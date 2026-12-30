#!/usr/bin/env bash
# 37-project-image.sh — the built silo-<name> project image (ticket-092), launched through run.sh with a
# TEMP fixture tree whose .silo-home is /home/dev: pi with the baked baseline packages, ACP adapters,
# validate-agent-output, claude/codex, offline pi delegation (harness agents answer ACP initialize,
# dispatch tools register), relaunch persistence, and a secret scan of the whole image.
# Standalone: bash test/37-project-image.sh   (test.sh quick sources it; it skips when the image is not built).
# SILO_TEST_IMAGE overrides the tag (default: the real tree's silo-silo:latest). Needs about 8 GB free
# in /var/tmp for the exported image.
# SILO_TEST_DISTROS='debian fedora tumbleweed' runs once per distro against silo-fixture-<distro>:latest;
# SILO_TEST_BUILD=1 first builds that image with `silo build` in a temporary tree with distro: <distro>.

# WARN: test.sh sources this file, so it ends with `return` there; `exit` only when run standalone.
pi_standalone=0
declare -F assert_eq >/dev/null 2>&1 || pi_standalone=1

if [ -n "${SILO_TEST_DISTROS:-}" ] && [ -z "${SILO_TEST_DISTRO:-}" ]; then
  pi_rc=0
  for pi_d in $SILO_TEST_DISTROS; do
    printf '\n== project image: %s ==\n' "$pi_d"
    SILO_TEST_DISTRO="$pi_d" SILO_TEST_IMAGE="" bash "${BASH_SOURCE[0]}" || pi_rc=1
  done
  [ "$pi_standalone" = 1 ] && exit "$pi_rc"
  assert_eq "project image: every distro in SILO_TEST_DISTROS passed" "0" "$pi_rc"
  return 0
fi

if [ "$pi_standalone" = 1 ]; then
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

pi_distro="${SILO_TEST_DISTRO:-}"
case "$pi_distro" in
  ""|debian|fedora|tumbleweed) ;;
  *) echo "37-project-image.sh: unknown distro '$pi_distro' in SILO_TEST_DISTROS" >&2
     [ "$pi_standalone" = 1 ] && exit 2; fail "project image: distro '$pi_distro'" "unknown"; return 0 ;;
esac
pi_default=silo-silo:latest
[ -z "$pi_distro" ] || pi_default="silo-fixture-$pi_distro:latest"
pi_image="${SILO_TEST_IMAGE:-$pi_default}"
# WHY: only the implicit default may be absent; a requested distro or image that is missing would
# otherwise report success without testing anything.
pi_missing() {
  if [ -n "$pi_distro" ] || [ -n "${SILO_TEST_IMAGE:-}" ]; then fail "project image: $pi_image requested" "$1"
  else skip "project image: all checks" "$1"; fi
}
if ! have_cmd podman; then
  pi_missing "podman not installed"
  [ "$pi_standalone" = 1 ] || return 0; t_summary; exit $?
fi
if [ -n "$pi_distro" ] && [ "${SILO_TEST_BUILD:-}" = 1 ]; then
  # Real HOME: silo build reads the host's pi sources, like the real tree's build.
  pi_build="$(mktemp -d)"; T_TMP+=("$pi_build")
  mkdir -p "$pi_build/.silo"; chmod 700 "$pi_build/.silo"
  printf 'version: 1\nname: fixture-%s\ndistro: %s\nsnapshot:\n  roots:\n    - ~/dotfiles-common\n    - ~/dotfiles-prv\n' \
    "$pi_distro" "$pi_distro" > "$pi_build/.silo/silo.yaml"
  chmod 600 "$pi_build/.silo/silo.yaml"
  pi_started=$SECONDS
  (cd "$pi_build" && env -u SILOAI_DATA_PROFILE SILOAI_LAYER=custom "$REPO/silo" init --containerfile >/dev/null \
     && env -u SILOAI_DATA_PROFILE "$REPO/silo" build) > "$pi_build/build.log" 2>&1; pi_rc=$?
  if [ "$pi_rc" = 0 ]; then
    pi_image="$(sed -n 's/^image: \([^ ]*\) [^ ]*$/\1/p' "$pi_build/build.log" | tail -n 1)"
  fi
  tail -2 "$pi_build/build.log" | sed 's/^/    /'
  assert_eq "build: silo build of $pi_image exits 0 ($((SECONDS - pi_started)) s)" "0" "$pi_rc"
  # WARN: an earlier image with the same tag must not stand in for a failed build.
  if [ "$pi_rc" != 0 ]; then [ "$pi_standalone" = 1 ] || return 0; t_summary; exit 1; fi
fi
if ! have_image "$pi_image"; then
  pi_missing "image $pi_image not built (run: silo build in its tree, or SILO_TEST_BUILD=1)"
  [ "$pi_standalone" = 1 ] || return 0; t_summary; exit $?
fi

# secret scan: every layer of the exported image (inherited ones included) and the image config, whole files
# in overlapping chunks; only allowlisted findings whose file content matches the reviewed digest pass.
# WHY (ticket-134): the export and the scan only read the image, so they run while the launches below do;
# the asserts at the end wait for them.
scan_dir="$(mktemp -d -p /var/tmp silo-image-scan.XXXXXX)"; T_TMP+=("$scan_dir")
(
  if podman save --format docker-archive -o "$scan_dir/image.tar" "$pi_image" >/dev/null 2>&1; then
    python3 "$REPO/test/image-secret-scan.py" "$scan_dir/image.tar" "$REPO/test/fixtures/image-secret-allowlist.tsv" \
      >"$scan_dir/scan.out" 2>&1
    echo "$?" >"$scan_dir/scan.rc"
  else
    echo save-failed >"$scan_dir/scan.rc"
  fi
  rm -f "$scan_dir/image.tar"
) </dev/null & pi_scan_pid=$!
# distro identity; the label is what launches compare.
pi_label="$(podman image inspect --format '{{index .Config.Labels "io.siloai.distro"}}' "$pi_image")"
[ -z "$pi_distro" ] || assert_eq "distro: image label io.siloai.distro" "$pi_distro" "$pi_label"
case "${pi_distro:-$pi_label}" in
  debian) pi_os=debian ;; fedora) pi_os=fedora ;; tumbleweed) pi_os=opensuse-tumbleweed ;; *) pi_os="" ;;
esac
pi_ident="$(podman run --rm --entrypoint sh "$pi_image" -c '. /etc/os-release; echo "os=$ID"
test -x /bin/bash && echo bash
[ -s "$SSL_CERT_FILE" ] && echo cabundle' 2>&1)"
if [ -n "$pi_os" ]; then assert_contains "distro: /etc/os-release ID $pi_os" "$pi_ident" "os=$pi_os"
else skip "distro: /etc/os-release ID" "image has no io.siloai.distro label (built before ticket-120)"; fi
t_nix_absent "$pi_image"
assert_contains "image: /bin/bash present" "$pi_ident" "bash"
assert_contains "image: SSL_CERT_FILE names an existing CA bundle" "$pi_ident" "cabundle"

pi_root="$(mktemp -d)"; T_TMP+=("$pi_root")
pi_root="$(cd "$pi_root" && pwd -P)"
pi_tree="$pi_root/tree"
pi_home="$pi_tree/.silo-home"
mkdir -p "$pi_tree/.silo" "$pi_tree/w"; chmod 700 "$pi_tree/.silo"
printf 'version: 1\nworkspace: cwd\nimage: %s\nvariants:\n  offline: {harden: true, network: none}\n' "$pi_image" \
  > "$pi_tree/.silo/silo.yaml"
chmod 600 "$pi_tree/.silo/silo.yaml"
# The seed silo build would have written beside this image's Containerfile.
podman run --rm --entrypoint cat "$pi_image" /opt/silo-pi/seed.json > "$pi_tree/.silo/pi-seed.json"
baseline="$(podman run --rm --entrypoint cat "$pi_image" /opt/silo-pi/pi-private/settings.json)"

# Real HOME here: rootless podman finds its image store through it; project mode mounts nothing from it.
pi_run() { (cd "$pi_tree/w" && env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE "$REPO/run.sh" bash -c "$1" </dev/null 2>&1); }

out="$(pi_run 'export PI_OFFLINE=1
pi --version 2>&1 | sed "s/^/pi-version /"
for c in claude-agent-acp codex-acp validate-agent-output; do echo "path $c $(command -v $c)"; done
claude --version 2>&1 | sed "s/^/claude-version /"
codex --version 2>&1 | sed "s/^/codex-version /"
pi list 2>&1 | sed "s/^/pi-list /"
root=$(npm root -g)
jq -r ".packages[] | if type == \"string\" then . else .source end
       | [., (if startswith(\"npm:\") then sub(\"^npm:\"; \"\") | sub(\"@[^@/]+$\"; \"\") else . end)] | @tsv" \
  ~/.pi/agent/settings.json | while IFS="$(printf "\t")" read -r p n; do
  case "$p" in
    npm:*) echo "resolved $p $(jq -r .version "$root/$n/package.json" 2>/dev/null)" ;;
    /*)    [ -f "$p/package.json" ] && echo "resolved $p local" ;;
  esac
done
[ -e ~/.pi/agent/npm ] && echo "home-npm-present"
true')"
assert_contains "pi: --version" "$out" "pi-version "
assert_absent   "pi: --version not an error" "$out" "pi-version bash:"
for c in claude-agent-acp codex-acp validate-agent-output; do
  assert_contains "PATH: $c" "$out" "path $c /"
done
assert_contains "claude: --version" "$out" "claude-version "
assert_absent   "claude: binary found" "$out" "claude-version bash:"
assert_contains "codex: --version" "$out" "codex-version codex"
pkg_count=0
while IFS= read -r pkg; do
  pkg_count=$((pkg_count+1))
  case "$pkg" in
    "~/"*) assert_contains "pi list: harness (as /opt/pi-acp-harness)" "$out" "pi-list   /opt/pi-acp-harness"
           assert_contains "harness: package.json present" "$out" "resolved /opt/pi-acp-harness local" ;;
    npm:*) name="${pkg#npm:}"; name="${name%@*}"
           assert_contains "pi list: $pkg" "$out" "pi-list   $pkg"
           assert_contains "pi list: $pkg resolves to the baked copy" "$out" "pi-list     /opt/npm-global/lib/node_modules/$name"
           assert_contains "baked version resolves: $pkg" "$out" "resolved $pkg ${pkg##*@}" ;;
  esac
done < <(jq -r '.packages[] | if type == "string" then . else .source end' <<<"$baseline")
# WHY: the count follows the host's pi baseline (14 in ticket-092, 10 by ticket-145); an image this run built
# must bake every package its build context seeded, and any image must carry a non-empty baseline.
if [ -n "$pi_distro" ] && [ "${SILO_TEST_BUILD:-}" = 1 ] && [ -f "$pi_build/.silo/build/pi/seed.json" ]; then
  assert_eq     "pi list: baseline has every seeded package" \
    "$(jq '.settings.packages | length' "$pi_build/.silo/build/pi/seed.json")" "$pkg_count"
else
  assert        "pi list: baseline is not empty" test "$pkg_count" -gt 0
fi
assert_absent   "pi: nothing installed into the home at launch" "$out" "home-npm-present"
assert_eq       "home: acp providers configured" "claude-agent-acp codex-acp" \
  "$(jq -r '[.acp.agents.claude.command, .acp.agents.codex.command] | join(" ")' "$pi_home/.pi/agent/settings.json")"

# pi delegation (ticket-102), offline: the project launch argv of run.sh plus --network=none and the
# read-only test fixtures. The agents' launch commands come from the harness registry, as pi's
# dispatch tools resolve them; only ACP initialize is sent, so no login or model is involved.
pi_offline() {
  podman run --rm -i --network=none --userns=keep-id:uid=1000,gid=1000 --security-opt label=disable \
    -e HOME=/home/dev -e PATH=/home/dev/.local/bin:/opt/npm-global/bin:/opt/siloai/bin:/opt/mise/shims:/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin \
    -v "$pi_home:/home/dev" -v "$pi_tree/w:$pi_tree/w" -v "$REPO/test/fixtures:/opt/silo-test:ro" -w "$pi_tree/w" \
    "$pi_image" bash -c "$1" </dev/null 2>&1
}
# WHY: the *-npx agents are the launches of harness commits before 7929ccb (claude, codex) and 3ef7774
# (agy); an image baked with an older harness still runs them through the npx wrapper. A config may not
# redefine a built-in, so they get their own names.
mkdir -p "$pi_tree/w/legacy-npx/.pi-dispatch"
printf '{"agents":{%s,%s,%s}}\n' \
  '"claude-npx":{"command":"npx","args":["-y","@agentclientprotocol/claude-agent-acp@latest"],"family":"anthropic"}' \
  '"codex-npx":{"command":"npx","args":["-y","@agentclientprotocol/codex-acp@latest"],"family":"openai"}' \
  '"agy-npx":{"command":"npx","args":["-y","antigravity-acp@1.2.0"],"family":"google"}' \
  > "$pi_tree/w/legacy-npx/.pi-dispatch/config.json"
acp="$(pi_offline 'node --input-type=module -e "
const { BUILTIN_AGENTS: b } = await import(\"/opt/pi-acp-harness/src/core/registry.js\");
for (const n of [\"claude\", \"codex\", \"pi\", \"agy\"]) console.log(\"builtin\", n, [b[n].command, ...b[n].args].join(\" \"));
" | while read -r _ n cmd rest; do echo "builtin $n $cmd${rest:+ $rest}"; echo "resolve $n $(command -v "$cmd")"; done
node /opt/silo-test/acp-initialize.mjs /opt/pi-acp-harness claude codex pi agy
(cd legacy-npx && node /opt/silo-test/acp-initialize.mjs /opt/pi-acp-harness claude-npx codex-npx agy-npx)
[ -e ~/.npm/_npx ] && echo "npx-cache-present"; true')"
pins="$(podman image inspect --format '{{index .Labels "io.siloai.claude-agent-acp.version"}} {{index .Labels "io.siloai.codex-acp.version"}} {{index .Labels "io.siloai.pi-acp.version"}}' "$pi_image")"
read -r pin_claude pin_codex pin_pi <<<"$pins"
check_acp() {
  local line proc
  line="$(grep "^acp $1 " <<<"$acp")"; proc="${line#* proc=}"; proc="${proc%% protocol=*}"
  # WHY: Tumbleweed's /usr/bin/node is a launcher; the process it starts is the versioned node24 binary.
  proc="$(sed -E 's/(^| )node[0-9]+ /\1node /g' <<<"$proc")"
  assert_contains "dispatch $1: harness launch command" "$line" "acp $1 ok launch=$2 proc="
  assert_contains "dispatch $1: ACP initialize answered offline by the baked adapter" "$line" " protocol=1 agent=$4"
  assert_contains "dispatch $1: runs $3" "$proc" "$3"
  assert_absent   "dispatch $1: no npx process" "$proc" "npx"
}
# WARN: not named `builtin`: test.sh sources every phase into one shell, where that would shadow the shell builtin.
pi_builtin() { sed -n "s/^builtin $1 //p" <<<"$acp"; }
for n in claude codex pi agy; do
  assert_contains "harness registry: built-in $n read from /opt/pi-acp-harness" "$acp" "builtin $n "
done
assert_eq "harness registry: claude resolves to the baked adapter" \
  "resolve claude /opt/npm-global/bin/claude-agent-acp" "$(grep '^resolve claude ' <<<"$acp")"
assert_eq "harness registry: codex resolves to the baked adapter" \
  "resolve codex /opt/npm-global/bin/codex-acp" "$(grep '^resolve codex ' <<<"$acp")"
check_acp claude "$(pi_builtin claude)" "node /opt/npm-global/bin/claude-agent-acp" "@agentclientprotocol/claude-agent-acp@$pin_claude"
check_acp codex  "$(pi_builtin codex)" "node /opt/npm-global/bin/codex-acp" "@agentclientprotocol/codex-acp@$pin_codex"
check_acp pi     "$(pi_builtin pi)" "node /opt/npm-global/bin/pi-acp" "pi-acp@$pin_pi"
check_acp agy    "$(pi_builtin agy)" "agy acp" "Antigravity ACP Server@"
check_acp claude-npx "npx -y @agentclientprotocol/claude-agent-acp@latest" "node /opt/npm-global/bin/claude-agent-acp" "@agentclientprotocol/claude-agent-acp@$pin_claude"
check_acp codex-npx  "npx -y @agentclientprotocol/codex-acp@latest" "node /opt/npm-global/bin/codex-acp" "@agentclientprotocol/codex-acp@$pin_codex"
check_acp agy-npx    "npx -y antigravity-acp@1.2.0" "agy acp" "Antigravity ACP Server@"
assert_absent   "dispatch: no npx cache written" "$acp" "npx-cache-present"
# Any argv other than the harness built-ins must reach the real npx; offline npm fails it with ENOTCACHED.
npx_other="$(pi_offline 'export npm_config_offline=true
for a in "-y @agentclientprotocol/claude-agent-acp" "-y @agentclientprotocol/codex-acp@2.6.0" \
         "-y antigravity-acp@1.1.0" "-y antigravity-acp@1.2.0 --help"; do
  printf "npx %s => %s\n" "$a" "$(timeout 60 npx $a 2>&1 | grep -o "ENOTCACHED\|^silo:" | sed -n 1p)"
done')"
for a in "-y @agentclientprotocol/claude-agent-acp" "-y @agentclientprotocol/codex-acp@2.6.0" \
         "-y antigravity-acp@1.1.0" "-y antigravity-acp@1.2.0 --help"; do
  assert_contains "npx wrapper: '$a' goes to the real npx" "$npx_other" "npx $a => ENOTCACHED"
done
tools="$(pi_offline 'export SILO_TOOLS_OUT=/tmp/tools
echo "{\"id\":\"s\",\"type\":\"get_state\"}" | timeout 120 pi --mode rpc --offline --no-session -e /opt/silo-test/pi-tools-probe.js >/dev/null 2>&1
cat /tmp/tools')"
for t in dispatch pair dispatch_status steer cancel; do
  assert_contains "pi dispatch extension registers $t" "$tools" "$t	/opt/pi-acp-harness/index.js"
done

# agy credential store (ticket-109): no session bus reaches a project container, even when the host has
# one, so agy keeps its login in the home's token file. Offline and without a login: agy only selects it.
agy_out="$(cd "$pi_tree/w" && env -u SILOAI_DATA_PROFILE -u SILOAI_IMAGE SILOAI_VARIANT=offline \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent/silo-test-bus "$REPO/run.sh" bash -c '
echo "bus=${DBUS_SESSION_BUS_ADDRESS-unset}"
ifaces="$(ls /sys/class/net 2>/dev/null | tr "\n" " ")"
echo "ifaces=[$ifaces]"
[ "$ifaces" = "lo " ] || { echo "agy probe aborted: network interfaces present"; exit 1; }
AGY_CLI_DISABLE_AUTO_UPDATE=true timeout 15 agy -p hello --log-file /tmp/agy.log </dev/null >/dev/null 2>&1
grep -h -o "Using file-based token storage because [a-zA-Z -]*" /tmp/agy.log' </dev/null 2>&1)"
assert_contains "agy: DBUS_SESSION_BUS_ADDRESS unset in the project container" "$agy_out" "bus=unset"
assert_contains "agy: only the loopback interface in the container" "$agy_out" "ifaces=[lo ]"
assert_absent   "agy: probe not aborted by a network interface" "$agy_out" "agy probe aborted"
assert_contains "agy: file token store selected" "$agy_out" "Using file-based token storage because no D-Bus session bus detected"
assert "agy: no token file written without a login" test ! -e "$pi_home/.gemini/antigravity-cli/antigravity-oauth-token"
assert_contains "default launch: DBUS_SESSION_BUS_ADDRESS unset" \
  "$(DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent/silo-test-bus pi_run 'echo "bus=${DBUS_SESSION_BUS_ADDRESS-unset}"')" "bus=unset"

# relaunch: an in-container edit and fake logins survive byte-identically
pi_run 'jq ".siloTestEdit = 1" ~/.pi/agent/settings.json > /tmp/s && cat /tmp/s > ~/.pi/agent/settings.json' >/dev/null
printf '{"fake": "pi-login"}\n' > "$pi_home/.pi/agent/auth.json"; chmod 600 "$pi_home/.pi/agent/auth.json"
mkdir -p "$pi_home/.codex"; printf '{"fake": "codex-login"}\n' > "$pi_home/.codex/auth.json"
sums="$(cd "$pi_home" && sha256sum .pi/agent/auth.json .codex/auth.json)"
again="$(pi_run 'jq -r .siloTestEdit ~/.pi/agent/settings.json; cd ~ && sha256sum .pi/agent/auth.json .codex/auth.json')"
assert_contains "relaunch: home edit preserved" "$again" $'1\n'
assert_contains "relaunch: auth files byte-identical in the container" "$again" "$sums"
assert_eq       "relaunch: auth files byte-identical on the host" "$sums" "$(cd "$pi_home" && sha256sum .pi/agent/auth.json .codex/auth.json)"

wait "$pi_scan_pid"
rc="$(cat "$scan_dir/scan.rc" 2>/dev/null)"
if [ -n "$rc" ] && [ "$rc" != save-failed ]; then
  scan="$(cat "$scan_dir/scan.out")"
  assert_eq       "secret scan: no unreviewed credential file or token pattern in any layer" "0" "$rc"
  [ "$rc" = 0 ] || printf '%s\n' "$scan" | grep -v '^allowed' | sed -n '1,20p' | sed 's/^/    /'
  assert_contains "secret scan: covered every layer and the config" "$scan" "layer(s) and the image config: 0 unexpected, 0 changed"
  layers="$(podman image inspect --format '{{len .RootFS.Layers}}' "$pi_image")"
  assert_contains "secret scan: layer count matches the image ($layers)" "$scan" "scanned $layers layer(s)"
else
  fail "secret scan: podman save failed" "${rc:-no result}"
fi

if [ "$pi_standalone" = 1 ]; then t_summary; exit $?; fi
