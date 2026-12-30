#!/usr/bin/env bash
# 10-base.sh — siloai-<distro> base images and build.sh argument checks.
# Standalone: bash test/10-base.sh   (also sourced by test.sh quick)

base_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  base_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

# _base_probe <image> — one container prints everything _base_check and _agent_versions assert.
_base_probe() {
  podman run --rm "$1" bash -lc '
    . /etc/os-release
    echo "distro:$ID"
    for c in claude codex agy vibe uv bun aws gh node upgrade-all; do command -v "$c" >/dev/null 2>&1 && echo "have:$c"; done
    for c in kilo opencode crush pi plantuml csearch; do command -v "$c" >/dev/null 2>&1 && echo "leak:$c"; done
    echo "npmown:$(stat -c %U /opt/npm-global 2>/dev/null)"
    for c in mise shellcheck; do command -v "$c" >/dev/null 2>&1 && echo "have:$c"; done
    echo "mise:env=${MISE_DATA_DIR:-}:${MISE_CONFIG_DIR:-}"
    case ":$PATH:" in *:/opt/mise/shims:*) echo "mise:shims-on-login-path" ;; esac
    command -v mise >/dev/null 2>&1 && echo "mise:ver=$(mise --version 2>/dev/null | sed -n 1p)"
    echo "mise:own=$(stat -c %U /opt/mise /opt/mise/shims /etc/mise 2>/dev/null | tr "\n" " ")"
    [ -s "$SSL_CERT_FILE" ] && echo "cabundle:ok"
    tmux -L siloai-test new-session -d -s probe "sleep 30"
    echo "tmux:mouse=$(tmux -L siloai-test show-options -gv mouse)"
    echo "tmux:focus-events=$(tmux -L siloai-test show-options -gv focus-events)"
    echo "tmux:history-limit=$(tmux -L siloai-test show-options -gv history-limit)"
    echo "tmux:window-size=$(tmux -L siloai-test show-options -wgv -t probe:0 window-size)"
    echo "tmux:set-clipboard=$(tmux -L siloai-test show-options -sv set-clipboard)"
    tmux -L siloai-test kill-server
    for c in claude codex agy; do printf "ver:%s:%s\n" "$c" "$("$c" --version 2>&1 | sed -n 1p)"; done
    npm ls -g --depth=0 2>/dev/null | sed -n "s/^.* \(@[^@ ]*\|[a-z][^@ ]*\)@.*/npm:\1/p"
  ' 2>/dev/null
}

# _mise_check <image> <os id> <probe output> — pinned mise and shellcheck (ticket-145). WHY: Debian is the
# acceptance distro; a Fedora or Tumbleweed image built before ticket-145 is reported as a skip to rebuild.
_mise_check() {
  local img="$1" id="$2" out="$3"
  if [ "$id" != debian ] && ! grep -q "^have:mise$" <<<"$out"; then
    skip "$img: mise and shellcheck" "image predates ticket-145 (rebuild: build.sh --distro ${id#opensuse-})"; return 0
  fi
  assert_contains "$img has mise" "$out" "have:mise"
  assert_contains "$img has shellcheck" "$out" "have:shellcheck"
  assert_contains "$img: mise is the pinned version" "$out" \
    "mise:ver=$(sed -n 's/^MISE_VERSION=//p' "$REPO/lib/25-mise.sh") "
  assert_contains "$img: MISE_DATA_DIR=/opt/mise, MISE_CONFIG_DIR=/etc/mise" "$out" "mise:env=/opt/mise:/etc/mise"
  assert_contains "$img: mise shims on the login PATH" "$out" "mise:shims-on-login-path"
  assert_contains "$img: dev owns the mise dirs" "$out" "mise:own=dev dev dev "
}

_base_check() {
  local img="$1" expected_id="$2" out="$3" c
  have_image "$img" || { skip "base checks ($img)" "$img not built"; return 0; }
  assert_contains "$img: distro identity" "$out" "distro:$expected_id"
  for c in claude codex agy vibe uv bun aws gh node upgrade-all; do assert_contains "$img has $c" "$out" "have:$c"; done
  for c in kilo opencode crush pi plantuml csearch; do assert_absent "$img lacks custom-only $c" "$out" "leak:$c"; done
  assert_contains "$img: npm-global owned by dev (F20/npm_global_ownership)" "$out" "npmown:dev"
  _mise_check "$img" "$expected_id" "$out"
  t_nix_absent "$img"
  assert_contains "$img: SSL_CERT_FILE names an existing CA bundle" "$out" "cabundle:ok"
  assert_contains "$img: tmux mouse enabled" "$out" "tmux:mouse=on"
  assert_contains "$img: tmux focus events enabled" "$out" "tmux:focus-events=on"
  assert_contains "$img: tmux history retained" "$out" "tmux:history-limit=100000"
  assert_contains "$img: tmux largest-client sizing" "$out" "tmux:window-size=largest"
  assert_contains "$img: tmux secure clipboard mode" "$out" "tmux:set-clipboard=external"
  _agent_versions "$img" "$out" claude codex agy
}

# _agent_versions <image> <probe output> <agent...> — every agent runs --version (ticket-126: a Node mismatch
# fails only at run time, so `command -v` is not enough). An image of the staged layout (ticket-127) carries
# io.siloai.agent.<agent>.version, and --version must report exactly that.
_agent_versions() {
  local img="$1" out="$2" a want got; shift 2
  for a in "$@"; do
    got="$(printf '%s\n' "$out" | sed -n "s/^ver:$a://p")"
    want="$(podman image inspect --format "{{index .Config.Labels \"io.siloai.agent.$a.version\"}}" "$img" 2>/dev/null)"
    case "$want" in
      ""|"<no value>"|latest) assert "$img: $a --version prints a version" test -n "$(printf '%s' "$got" | grep -E '[0-9]+\.[0-9]+')" ;;
      *) assert_contains "$img: $a --version is the labelled $want" " $got " "$want" ;;
    esac
  done
  # WHY: each agent stage is copied into one npm root; npm must still list every copied package.
  case " $* " in *" claude "*) assert_contains "$img: npm lists claude-code" "$out" "npm:@anthropic-ai/claude-code" ;; esac
  case " $* " in *" codex "*) assert_contains "$img: npm lists codex" "$out" "npm:@openai/codex" ;; esac
}
# WHY (ticket-134): the three images boot at the same time; the asserts then read their output in order.
bp_dir="$(mktemp -d)"; T_TMP+=("$bp_dir"); bp_pids=()
for bp_img in siloai-debian siloai-fedora siloai-tumbleweed; do
  have_image "$bp_img:latest" || continue
  _base_probe "$bp_img:latest" >"$bp_dir/$bp_img" & bp_pids+=("$!")
done
for bp_pid in ${bp_pids[@]+"${bp_pids[@]}"}; do wait "$bp_pid"; done
_base_check siloai-debian:latest debian "$(cat "$bp_dir/siloai-debian" 2>/dev/null)"
_base_check siloai-fedora:latest fedora "$(cat "$bp_dir/siloai-fedora" 2>/dev/null)"
_base_check siloai-tumbleweed:latest opensuse-tumbleweed "$(cat "$bp_dir/siloai-tumbleweed" 2>/dev/null)"

# build.sh (ticket-114): only build.sh names the image, so a passthrough --tag/--manifest/--output/--cache-to
# (before or after --) is refused before the runtime is called. Stub runtime; nothing is built.
bb_dir="$(mktemp -d)"; T_TMP+=("$bb_dir")
# the stub writes an image ID into --iidfile, as podman and docker do; no image exists before a build
cat > "$bb_dir/podman" <<STUB
#!/usr/bin/env bash
# WHY: build.sh's Docker builder preflight; not logged, so the call lists stay the build calls only.
[ "\$1 \$2" != "buildx inspect" ] || { echo "Driver: \${BB_DRIVER:-docker}"; exit 0; }
echo "\$*" >> "$bb_dir/calls"
[ "\$1 \$2" != "image exists" ] || exit 1
prev=""; for a in "\$@"; do [ "\$prev" != --iidfile ] || echo "sha256:stub\${#a}" > "\$a"; prev="\$a"; done
exit 0
STUB
chmod +x "$bb_dir/podman"; cp "$bb_dir/podman" "$bb_dir/docker"
bb_versions=(--agent-version claude=2.1.329 --agent-version codex=0.171.0 --agent-version agy=1.5.18)
for bb_arg in "--tag siloai-debian:latest" "-- --tag siloai-debian:latest" "-- -t siloai-custom:latest" \
              "-- --tag=siloai-debian:latest" "--manifest siloai-debian:latest" "-- --output type=docker" \
              "-- --cache-to registry.example/cache" "--cache-to=registry.example/cache" \
              "-- -qt siloai-debian:latest" "-qtsiloai-custom:latest" "-- -qo type=docker"; do
  : > "$bb_dir/calls"
  # shellcheck disable=SC2086
  out="$(SILOAI_RUNTIME="$bb_dir/podman" bash "$REPO/build.sh" --distro fedora "${bb_versions[@]}" $bb_arg 2>&1)"; rc=$?
  assert_eq       "build.sh: --distro fedora $bb_arg refused" "2" "$rc"
  assert_contains "build.sh: $bb_arg message" "$out" "build.sh names the image itself"
  assert_eq       "build.sh: $bb_arg calls no runtime" "" "$(cat "$bb_dir/calls")"
done
# ticket-127: build.sh picks the stage and writes each stage's ID file itself
for bb_arg in "--target os" "-- --target=tools" "--iidfile /tmp/x" "-- --iidfile=/tmp/x"; do
  : > "$bb_dir/calls"
  # shellcheck disable=SC2086
  out="$(SILOAI_RUNTIME="$bb_dir/podman" bash "$REPO/build.sh" --distro fedora "${bb_versions[@]}" $bb_arg 2>&1)"; rc=$?
  assert_eq       "build.sh: $bb_arg refused" "2:" "$rc:$(cat "$bb_dir/calls")"
  assert_contains "build.sh: $bb_arg message" "$out" "build.sh builds every stage itself"
done
# ticket-132: one Containerfile for every distro; DISTRO comes from --distro only, so the tag names what was built
for bb_arg in "-- --build-arg DISTRO=debian" "-- --build-arg=DISTRO=debian" "--build-arg DISTRO"; do
  : > "$bb_dir/calls"
  # shellcheck disable=SC2086
  out="$(SILOAI_RUNTIME="$bb_dir/podman" bash "$REPO/build.sh" --distro fedora "${bb_versions[@]}" $bb_arg 2>&1)"; rc=$?
  assert_eq       "build.sh: $bb_arg refused before the runtime" "2:" "$rc:$(cat "$bb_dir/calls")"
  assert_contains "build.sh: $bb_arg message" "$out" "pass the distro with --distro"
done
for bb_arg in "--agent-version kilo=1.0" "--agent-version claude" "--agent-version claude=1.0;rm" "--pull sometimes"; do
  # shellcheck disable=SC2086
  out="$(SILOAI_RUNTIME="$bb_dir/podman" bash "$REPO/build.sh" --distro fedora $bb_arg 2>&1)"; rc=$?
  assert_eq "build.sh: $bb_arg refused" "2" "$rc"
done
bb_build() { : > "$bb_dir/calls"; SILOAI_RUNTIME="$bb_dir/${BB_RT:-podman}" bash "$REPO/build.sh" --distro "${BB_DISTRO:-fedora}" "${bb_versions[@]}" "$@" >"$bb_dir/out" 2>&1; }
bb_order() { while read -r l; do case "$l" in build*) t="$(printf '%s\n' "$l" | grep -o -- '--target [a-z-]*' | cut -d' ' -f2)"; printf '%s ' "${t:--}" ;; tag*) printf 'tag ' ;; esac; done <"$bb_dir/calls" | sed 's/ $//'; }
bb_stage_tags() { grep '^tag ' "$bb_dir/calls" | grep -v ':building-'; }
SILOAI_BUILD_EPOCH=1795132800 bb_build --pull always -- --build-arg DISTRO_REFRESH=2026-W48; rc=$?
bb_calls="$(cat "$bb_dir/calls")"; bb_final="$(grep '^build ' "$bb_dir/calls" | tail -n 1)"
assert_eq       "build.sh: the staged build exits 0" "0" "$rc"
assert_eq       "build.sh: the agent stages (each under a temporary name), tools, the final image, then the stage tags" \
  "agent-build tag agent-claude tag agent-codex tag agent-agy tag tools - tag tag tag tag tag" "$(bb_order)"
assert_eq       "build.sh: the agent stages come from Containerfile.agents" "4" "$(grep -- '--target agent-' "$bb_dir/calls" | grep -c -- "-f $REPO/Containerfile.agents ")"
assert_eq       "build.sh: tools and the final image come from the one Containerfile, for --distro" "2" \
  "$(grep '^build ' "$bb_dir/calls" | grep -c -- "-f $REPO/Containerfile --build-arg DISTRO=fedora --build-arg OS_BASE=registry.fedoraproject.org/fedora:latest ")"
assert_eq       "build.sh: no stage build is tagged (tags move only after the final build)" "" "$(grep -- '--target ' "$bb_dir/calls" | grep -- ' -t ')"
assert_contains "build.sh: the claude stage tag is distro-neutral" "$bb_calls" " siloai-agent-claude:2.1.329"
assert_contains "build.sh: so is agent-build" "$bb_calls" " siloai-agent-build:latest"
assert_contains "build.sh: the tools stage tag" "$bb_calls" "siloai-fedora-tools:latest"
assert_absent   "build.sh: no per-distro agent stage tag" "$bb_calls" "siloai-fedora-agent-"
assert_contains "build.sh: the final image copies the agents from this run's stages" "$bb_final" "--build-arg CLAUDE_IMAGE=siloai-agent-claude:building-"
assert_contains "build.sh: the final image names its stage images" "$bb_final" "--label io.siloai.stage.agent-claude=stub"
assert_contains "build.sh: the final image is siloai-fedora:latest with the refresh" "$bb_final" "-t siloai-fedora:latest --build-arg DISTRO_REFRESH=2026-W48"
assert_contains "build.sh: exact versions reach every build" "$bb_final" "--build-arg CLAUDE_VERSION=2.1.329 --build-arg CODEX_VERSION=0.171.0 --build-arg AGY_VERSION=1.5.18"
assert_contains "build.sh: podman gets the given --timestamp" "$bb_final" "--timestamp=1795132800"
assert_eq       "build.sh: tools pulls the distro base, every agent stage at least its pinned digest, the final build nothing" "1:4:1" \
  "$(grep -c -- '--pull=always' <<<"$bb_calls"):$(grep -c -- '--pull=missing' <<<"$bb_calls"):$(grep -c -- '--pull=never' <<<"$bb_calls")"
assert_eq       "build.sh: the temporary agent names are untagged afterwards (the images stay)" "4" "$(grep -cE '^untag [^ ]*:building-' "$bb_dir/calls")"
for bb_d in debian tumbleweed; do
  BB_DISTRO=$bb_d bb_build; rc=$?
  assert_eq       "build.sh: --distro $bb_d builds" "0" "$rc"
  assert_contains "build.sh: --distro $bb_d passes its distro and base image" "$(grep '^build ' "$bb_dir/calls" | tail -n 1)" \
    "-f $REPO/Containerfile --build-arg DISTRO=$bb_d --build-arg OS_BASE="
  assert_contains "build.sh: --distro $bb_d is siloai-$bb_d:latest" "$(grep '^build ' "$bb_dir/calls" | tail -n 1)" "-t siloai-$bb_d:latest"
done
assert_contains "build.sh: tumbleweed pulls by default" "$(grep -- '--target tools' "$bb_dir/calls")" "--pull=always"
bb_build -- --build-arg OS_BASE=registry.fedoraproject.org/fedora@sha256:0000
assert_eq       "build.sh: a passthrough OS_BASE replaces the default" "0:1" \
  "$(grep '^build ' "$bb_dir/calls" | tail -n 1 | grep -c 'OS_BASE=registry.fedoraproject.org/fedora:latest'):$(grep '^build ' "$bb_dir/calls" | tail -n 1 | grep -c 'OS_BASE=registry.fedoraproject.org/fedora@sha256:0000')"
# ticket-127 review: tools does not depend on the pinned Debian builder, so a --pull never run must still let
# a clean Fedora or Tumbleweed store fetch that digest (it never moves)
bb_build --pull never
assert_contains "build.sh: --pull never still fetches a missing pinned builder" "$(grep -- '--target agent-build' "$bb_dir/calls")" "--pull=missing"
assert_contains "build.sh: --pull never keeps the distro base" "$(grep -- '--target tools' "$bb_dir/calls")" "--pull=never"
# ticket-127: the stable timestamp is the default since the .pyc start test passed with lib/90-pyc-hash.sh;
# ticket-132: each file keeps its own, so an os change never moves the agent stages
env -u SILOAI_BUILD_EPOCH -u SILOAI_STABLE_TIMESTAMP bash -c "$(declare -f bb_build); bb_dir='$bb_dir'; REPO='$REPO'; bb_versions=(${bb_versions[*]}); bb_build"
assert_eq       "build.sh: by default the agent stages use Containerfile.agents' commit time" \
  "--timestamp=$(git -C "$REPO" log -1 --format=%ct -- Containerfile.agents)" "$(grep -- '--target agent-' "$bb_dir/calls" | grep -o -- '--timestamp=[0-9]*' | sort -u)"
assert_eq       "build.sh: and tools and the image the Containerfile's" \
  "--timestamp=$(git -C "$REPO" log -1 --format=%ct -- Containerfile)" "$(grep '^build ' "$bb_dir/calls" | grep -v -- '--target agent-' | grep -o -- '--timestamp=[0-9]*' | sort -u)"
assert_eq       "build.sh: by default the timestamp reaches all six builds" "6" "$(grep '^build ' "$bb_dir/calls" | grep -c -- '--timestamp=')"
env -u SILOAI_BUILD_EPOCH bash -c "$(declare -f bb_build); bb_dir='$bb_dir'; REPO='$REPO'; bb_versions=(${bb_versions[*]}); SILOAI_AGENTS_BUILD_EPOCH=1700000000 bb_build"
assert_eq       "build.sh: SILOAI_AGENTS_BUILD_EPOCH sets the agent stages' timestamp" "--timestamp=1700000000" \
  "$(grep -- '--target agent-' "$bb_dir/calls" | grep -o -- '--timestamp=[0-9]*' | sort -u)"
env -u SILOAI_BUILD_EPOCH -u SILOAI_STABLE_TIMESTAMP bash -c "$(declare -f bb_build); bb_dir='$bb_dir'; REPO='$REPO'; bb_versions=(${bb_versions[*]}); bb_build --no-stable-timestamp"
assert_eq       "build.sh: --no-stable-timestamp turns it off" "" "$(grep -o -- '--timestamp[^ ]*' "$bb_dir/calls")"
env -u SILOAI_BUILD_EPOCH bash -c "$(declare -f bb_build); bb_dir='$bb_dir'; REPO='$REPO'; bb_versions=(${bb_versions[*]}); SILOAI_STABLE_TIMESTAMP=0 bb_build"
assert_eq       "build.sh: SILOAI_STABLE_TIMESTAMP=0 turns it off" "" "$(grep -o -- '--timestamp[^ ]*' "$bb_dir/calls")"
SILOAI_BUILD_EPOCH=1795132800 BB_RT=docker bb_build --pull always; rc=$?
bb_calls="$(cat "$bb_dir/calls")"
assert_eq       "build.sh docker: exits 0" "0" "$rc"
assert_eq       "build.sh docker: no podman-only flag" "" "$(grep -oE -- '--timestamp|--pull=[a-z]+|--jobs|--build-context' <<<"$bb_calls")"
assert_contains "build.sh docker: SOURCE_DATE_EPOCH stands in for --timestamp" "$(grep '^build ' "$bb_dir/calls" | tail -n 1)" "--build-arg SOURCE_DATE_EPOCH=1795132800"
assert_eq       "build.sh docker: --pull always pulls in the tools build only (the agent digest is pinned)" "1" "$(grep -c -- '--pull ' <<<"$bb_calls")"
assert_eq       "build.sh docker: every stage build writes an ID file" "5" "$(grep -c -- '--iidfile ' <<<"$bb_calls")"
assert_eq       "build.sh docker: the temporary agent names are removed with rmi --no-prune (Docker has no untag)" "4" "$(grep -cE '^rmi --no-prune [^ ]*:building-' <<<"$bb_calls")"
# ticket-122: Docker builds need a builder with the docker driver; SILOAI_DOCKER_BUILDER reaches every build
BB_DRIVER=docker-container BB_RT=docker bb_build; rc=$?
assert_eq       "build.sh docker: a docker-container builder is refused (exit 2)" "2" "$rc"
assert_eq       "build.sh docker: a refused builder runs no build" "" "$(cat "$bb_dir/calls")"
assert_contains "build.sh docker: the refusal names SILOAI_DOCKER_BUILDER" "$(cat "$bb_dir/out")" "SILOAI_DOCKER_BUILDER=desktop-linux"
SILOAI_DOCKER_BUILDER=desktop-linux BB_RT=docker bb_build; rc=$?
assert_eq       "build.sh docker: SILOAI_DOCKER_BUILDER build exits 0" "0" "$rc"
assert_eq       "build.sh docker: --builder on all six builds" "6" "$(grep '^build ' "$bb_dir/calls" | grep -c -- '^build --builder desktop-linux ')"
SILOAI_DOCKER_BUILDER=desktop-linux bb_build
assert_eq       "build.sh podman: SILOAI_DOCKER_BUILDER ignored" "" "$(grep -- '--builder' "$bb_dir/calls")"
bb_build -- --build-arg CLAUDE_VERSION=2.1.330
assert_contains "build.sh: a passthrough <AGENT>_VERSION wins and names the stage" "$(cat "$bb_dir/calls")" " siloai-agent-claude:2.1.330"
# a failed final build moves no stage tag (the custom build would otherwise copy unpublished stages)
cat > "$bb_dir/failfinal" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$bb_dir/calls"
[ "\$1 \$2" != "image exists" ] || exit 1
prev=""; for a in "\$@"; do [ "\$prev" != --iidfile ] || echo "sha256:stub\${#a}" > "\$a"; prev="\$a"; done
case " \$* " in *" build "*" -t "*) exit 1 ;; esac
exit 0
STUB
chmod +x "$bb_dir/failfinal"
BB_RT=failfinal bb_build; rc=$?
assert_eq       "build.sh: a failed final build fails and tags no stage" "1:" "$rc:$(bb_stage_tags)"
assert_eq       "build.sh: and drops its temporary agent names" "4" "$(grep -cE '^untag [^ ]*:building-' "$bb_dir/calls")"
SILOAI_BUILD_CANDIDATE=1 bb_build; rc=$?
assert_contains "build.sh: a candidate build is siloai-<distro>:candidate" "$(grep '^build ' "$bb_dir/calls" | tail -n 1)" "-t siloai-fedora:candidate"
assert_eq       "build.sh: a candidate moves no stage tag" "0:" "$rc:$(bb_stage_tags)"
# ticket-132: an agent stage tag that holds an image built from the same inputs (files, version, platform,
# timestamp) is reused, so a second distro builds no agent stage. The stub records the inputs label of each
# stage build and answers it, and a fixed ID, for that stage's tag.
cat > "$bb_dir/rpodman" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$BB_CALLS"
[ "$1 $2" != "image exists" ] || exit 1
last="${*: -1}"
if [ "$1 $2" = "image inspect" ]; then
  case "$last" in siloai-agent-*) ;; *) exit 0 ;; esac
  st="${last%%:*}"; st="${st#siloai-}"
  printf 'sha256:reused-%s %s\n' "$st" "$(awk -v s="$st" '$1 == s { k = $2 } END { printf "%s", k }' "$BB_INPUTS")"
  exit 0
fi
prev="" target="" key=""
for a in "$@"; do
  [ "$prev" != --iidfile ] || echo "sha256:stub${#a}" > "$a"
  [ "$prev" != --target ] || target="$a"
  case "$prev:$a" in --label:io.siloai.agent-inputs=*) key="${a#*=}" ;; esac
  prev="$a"
done
[ -z "$key" ] || echo "$target $key" >> "$BB_INPUTS"
exit 0
STUB
chmod +x "$bb_dir/rpodman"
bb_rbuild() { BB_CALLS="$bb_dir/calls" BB_INPUTS="$bb_dir/inputs" BB_RT=rpodman SILOAI_BUILD_EPOCH=1795132800 bb_build "$@"; }
: > "$bb_dir/inputs"
BB_DISTRO=debian bb_rbuild; rc=$?
assert_eq       "build.sh reuse: the first distro builds every agent stage" "0:agent-build tag agent-claude tag agent-codex tag agent-agy tag tools - tag tag tag tag tag" "$rc:$(bb_order)"
BB_DISTRO=tumbleweed bb_rbuild; rc=$?
assert_eq       "build.sh reuse: a second distro builds tools and its image only" "0:tools - tag" "$rc:$(bb_order)"
assert_contains "build.sh reuse: it copies the agents from their stage tags" "$(grep '^build ' "$bb_dir/calls" | tail -n 1)" \
  "--build-arg CLAUDE_IMAGE=siloai-agent-claude:2.1.329 --build-arg CODEX_IMAGE=siloai-agent-codex:0.171.0 --build-arg AGY_IMAGE=siloai-agent-agy:1.5.18"
assert_contains "build.sh reuse: and labels the reused stage IDs" "$(grep '^build ' "$bb_dir/calls" | tail -n 1)" "--label io.siloai.stage.agent-claude=reused-agent-claude"
assert_contains "build.sh reuse: the reuse is reported" "$(cat "$bb_dir/out")" "[build] stage siloai-agent-claude:2.1.329 reused-agent-claude (reused: built from the same inputs)"
BB_DISTRO=fedora bb_rbuild -- --build-arg CLAUDE_VERSION=2.1.330; rc=$?
assert_eq       "build.sh reuse: a new agent version builds that agent's stage only" "0:agent-claude tag tools - tag tag" "$rc:$(bb_order)"
BB_DISTRO=fedora bb_rbuild --arch arm64; rc=$?
assert_eq       "build.sh reuse: another platform builds the agent stages again" "4" "$(grep -c -- '--target agent-' "$bb_dir/calls")"
BB_DISTRO=fedora SILOAI_REBUILD_AGENTS=1 bb_rbuild; rc=$?
assert_eq       "build.sh reuse: SILOAI_REBUILD_AGENTS=1 builds them again" "4" "$(grep -c -- '--target agent-' "$bb_dir/calls")"
BB_DISTRO=fedora bb_rbuild -- --no-cache; rc=$?
assert_eq       "build.sh reuse: so does a passthrough --no-cache" "4" "$(grep -c -- '--target agent-' "$bb_dir/calls")"
# ticket-132 review: a passthrough that reaches the agent stages is part of their key (a build arg that
# Containerfile.agents declares, also from the environment); one build.sh cannot hash turns reuse off
bb_agents() { grep -c -- '--target agent-' "$bb_dir/calls"; }
BB_DISTRO=fedora bb_rbuild -- --build-arg DISTRO_REFRESH=2026-W49
assert_eq       "build.sh reuse: a build arg the agent stages do not declare keeps the reuse" "0" "$(bb_agents)"
BB_DISTRO=fedora bb_rbuild -- --build-arg AGENT_BUILD_BASE=docker.io/library/debian@sha256:1111
assert_eq       "build.sh reuse: another AGENT_BUILD_BASE builds every agent stage again" "4" "$(bb_agents)"
BB_DISTRO=tumbleweed bb_rbuild -- --build-arg AGENT_BUILD_BASE=docker.io/library/debian@sha256:1111
assert_eq       "build.sh reuse: the same override is reused by the next distro" "0" "$(bb_agents)"
AGENT_BUILD_BASE=docker.io/library/debian@sha256:2222 BB_DISTRO=fedora bb_rbuild -- --build-arg AGENT_BUILD_BASE
assert_eq       "build.sh reuse: --build-arg NAME is keyed on the environment's value" "4" "$(bb_agents)"
BB_DISTRO=fedora bb_rbuild -- --build-arg-file /dev/null
assert_eq       "build.sh reuse: an input build.sh cannot hash (an args file) builds the agent stages" "4" "$(bb_agents)"
BB_DISTRO=fedora bb_rbuild -- --build-arg-file /dev/null
assert_eq       "build.sh reuse: and never reuses them" "4" "$(bb_agents)"
# ticket-132 review P2: --build-arg=AGENT_VERSION=value and env-sourced --build-arg AGENT_VERSION normalize
# before versions, stage tags and reuse keys, so neither reuses cached stages built for an older version
BB_DISTRO=fedora bb_rbuild; rc=$?
assert_eq       "build.sh reuse: establishing clean cached stages at 2.1.329" "0" "$rc"
BB_DISTRO=fedora bb_rbuild -- --build-arg=CLAUDE_VERSION=2.1.331; rc=$?
assert_eq       "build.sh reuse: --build-arg=AGENT_VERSION=val builds only that agent stage" "0:agent-claude tag tools - tag tag" "$rc:$(bb_order)"
assert_contains "build.sh reuse: --build-arg=AGENT_VERSION=val labels and tags the new version" "$(cat "$bb_dir/calls")" " siloai-agent-claude:2.1.331"
BB_DISTRO=tumbleweed bb_rbuild -- --build-arg CLAUDE_VERSION=2.1.331; rc=$?
assert_eq       "build.sh reuse: --build-arg AGENT_VERSION=val shares the reuse key" "0:0" "$rc:$(bb_agents)"
BB_DISTRO=fedora bb_rbuild; rc=$?
assert_eq       "build.sh reuse: restoring 2.1.329 before env-override check" "0:agent-claude tag tools - tag tag" "$rc:$(bb_order)"
CLAUDE_VERSION=2.1.332 BB_DISTRO=fedora bb_rbuild -- --build-arg CLAUDE_VERSION; rc=$?
assert_eq       "build.sh reuse: env-sourced --build-arg AGENT_VERSION builds only that agent stage" "0:agent-claude tag tools - tag tag" "$rc:$(bb_order)"
assert_contains "build.sh reuse: env-sourced --build-arg AGENT_VERSION tags the env version" "$(cat "$bb_dir/calls")" " siloai-agent-claude:2.1.332"
CLAUDE_VERSION=2.1.332 BB_DISTRO=tumbleweed bb_rbuild -- --build-arg=CLAUDE_VERSION; rc=$?
assert_eq       "build.sh reuse: env-sourced --build-arg=AGENT_VERSION shares the reuse key" "0:0" "$rc:$(bb_agents)"
bb_build -- --build-arg=CLAUDE_VERSION=; rc=$?
assert_eq       "build.sh: empty --build-arg AGENT_VERSION is refused" "2" "$rc"
# ticket-132 review: --multiarch reuses agent manifests too. The stub keeps a manifest store: a list name moved
# by tag keeps the digests of the list it came from, and each platform image answers its build's inputs label.
cat > "$bb_dir/rmpodman" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$BB_CALLS"
h() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
src() { awk -v r="$1" '$1 == r { s = $2 } END { print (s == "" ? r : s) }' "$BB_TAGS"; }
case "$1 $2" in
  "manifest inspect") n="$(src "$3")"; grep -q "^$n " "$BB_INPUTS" || exit 125
    printf '{"manifests":[{"digest": "sha256:%s","platform":{"architecture": "amd64"}},{"digest": "sha256:%s","platform":{"architecture": "arm64"}}]}\n' "$(h "$n-amd64")" "$(h "$n-arm64")" ;;
  "images -a") while read -r n _; do for a in amd64 arm64; do echo "sha256:$(h "$n-$a") img-$n-$a"; done; done < "$BB_INPUTS" ;;
  "image inspect") case "${*: -1}" in img-*) n="${*: -1}"; n="${n#img-}"; n="${n%-*}"
                     [ "${BB_ARM_KEY:-}" = "" ] || case "${*: -1}" in *-arm64) echo "$BB_ARM_KEY"; exit 0 ;; esac
                     awk -v n="$n" '$1 == n { print $2 }' "$BB_INPUTS" ;; esac ;;
  "image exists") exit 1 ;;
  "tag "*) echo "$3 $(src "$2")" >> "$BB_TAGS" ;;
  "build "*) m="" key="" prev=""
    for a in "$@"; do [ "$prev" != --manifest ] || m="$a"; case "$prev:$a" in --label:io.siloai.agent-inputs=*) key="${a#*=}" ;; esac; prev="$a"; done
    echo "$m ${key:--}" >> "$BB_INPUTS" ;;
esac
exit 0
STUB
chmod +x "$bb_dir/rmpodman"
: > "$bb_dir/minputs"; : > "$bb_dir/mtags"
bb_mbuild() { BB_CALLS="$bb_dir/calls" BB_INPUTS="$bb_dir/minputs" BB_TAGS="$bb_dir/mtags" BB_RT=rmpodman SILOAI_BUILD_EPOCH=1795132800 bb_build --multiarch "$@"; }
BB_DISTRO=debian bb_mbuild; rc=$?
assert_eq       "build.sh multiarch reuse: the first distro builds every agent manifest" "0:4" "$rc:$(bb_agents)"
BB_DISTRO=tumbleweed bb_mbuild; rc=$?
assert_eq       "build.sh multiarch reuse: a second distro builds tools and its image only" "0:0:2" "$rc:$(bb_agents):$(grep -c '^build ' "$bb_dir/calls")"
assert_contains "build.sh multiarch reuse: it copies the agents from their stage manifests" "$(grep '^build ' "$bb_dir/calls" | tail -n 1)" \
  "--build-arg CLAUDE_IMAGE=siloai-agent-claude:2.1.329 --build-arg CODEX_IMAGE=siloai-agent-codex:0.171.0 --build-arg AGY_IMAGE=siloai-agent-agy:1.5.18"
assert_eq       "build.sh multiarch reuse: and records their per-platform IDs" "1" \
  "$(grep '^build ' "$bb_dir/calls" | tail -n 1 | grep -oE -- '--label io.siloai.stage.agent-claude=amd64@sha256:[0-9a-f]{64},arm64@sha256:[0-9a-f]{64}' | grep -c .)"
assert_absent   "build.sh multiarch reuse: no agent tag moves" "$(grep '^tag ' "$bb_dir/calls")" " siloai-agent-"
BB_ARM_KEY=other BB_DISTRO=fedora bb_mbuild; rc=$?
assert_eq       "build.sh multiarch reuse: a platform image built from other inputs builds the stages again" "0:4" "$rc:$(bb_agents)"
BB_DISTRO=fedora bb_mbuild -- --build-arg AGENT_BUILD_BASE=docker.io/library/debian@sha256:1111; rc=$?
assert_eq       "build.sh multiarch reuse: so does an AGENT_BUILD_BASE override" "0:4" "$rc:$(bb_agents)"
BB_DISTRO=fedora SILOAI_REBUILD_AGENTS=1 bb_mbuild; rc=$?
assert_eq       "build.sh multiarch reuse: and SILOAI_REBUILD_AGENTS=1" "0:4" "$rc:$(bb_agents)"
# --multiarch builds every stage as a two-platform manifest, so the custom --multiarch build finds them
cat > "$bb_dir/mpodman" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$bb_dir/calls"
h() { printf '%s' "\$1" | sha256sum | cut -d' ' -f1; }
case "\$1 \$2" in
  "manifest inspect") printf '{"manifests":[{"digest": "sha256:%s","platform":{"architecture": "amd64"}},{"digest": "sha256:%s","platform":{"architecture": "%s"}}]}\n' "\$(h "\$3-amd64")" "\$(h "\$3-arm64")" "\${BB_SECOND_ARCH:-arm64}" ;;
  "images --no-trunc")
    n=\$(( \$(cat "$bb_dir/list-count" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$bb_dir/list-count"
    [ "\$n" != "\${BB_LIST_FAIL_AT:-}" ] || { echo "Error: fake list failure" >&2; exit 125; }
    for r in \${BB_EXISTING:-}; do echo "sha256:\$(h "prev-\$r") localhost/\$r"; done ;;
  "image exists") case "\$3" in *:building-*-0-*) [ -n "\${BB_PREEXIST:-}" ] || exit 1 ;; *) exit 1 ;; esac ;;
  "tag "*) [ "\$3" != "\${BB_TAG_FAIL:-}" ] || exit 125 ;;
esac
exit 0
STUB
chmod +x "$bb_dir/mpodman"
BB_RT=mpodman bb_build --multiarch; rc=$?
assert_eq       "build.sh multiarch: exits 0" "0" "$rc"
assert_eq       "build.sh multiarch: a manifest per stage and the image" "6" "$(grep '^build ' "$bb_dir/calls" | grep -c -- '--platform linux/amd64,linux/arm64 .*--manifest ')"
assert_contains "build.sh multiarch: the image copies the agents from this run's stage manifests" "$(grep '^build ' "$bb_dir/calls" | tail -n 1)" \
  "--build-arg CLAUDE_IMAGE=siloai-agent-claude:building-"
for st in agent-build agent-claude agent-codex agent-agy; do
  assert_contains "build.sh multiarch: stage $st is tagged" "$(grep '^tag ' "$bb_dir/calls")" " siloai-$st:"
done
assert_contains "build.sh multiarch: stage tools is tagged" "$(grep '^tag ' "$bb_dir/calls")" " siloai-fedora-tools:latest"
BB_SECOND_ARCH=amd64 BB_RT=mpodman bb_build --multiarch; rc=$?
assert_eq       "build.sh multiarch: a manifest without arm64 is refused and tags nothing" "1:" "$rc:$(grep '^tag ' "$bb_dir/calls")"
assert_eq       "build.sh multiarch: tags move without rmi -f" "" "$(BB_RT=mpodman bb_build --multiarch; grep -E '^rmi( .*)? -f' "$bb_dir/calls")"
# ticket-127 review P1 (measured, podman 5.4.2): a local tag names one platform's image only, so a later
# stage build with --pull=never fails for the other platform ("image not known")
BB_RT=mpodman bb_build --multiarch --pull never; rc=$?
assert_eq       "build.sh multiarch: --pull never still builds" "0" "$rc"
assert_eq       "build.sh multiarch: no build uses --pull=never" "" "$(grep '^build ' "$bb_dir/calls" | grep -o -- '--pull=never')"
assert_eq       "build.sh multiarch: every build takes the image of its own platform (missing)" "6" "$(grep '^build ' "$bb_dir/calls" | grep -c -- '--pull=missing')"
# ticket-127 review round 2: the image records each stage's image per platform, which the custom --multiarch
# build checks, and promotion only moves names: a failed tag puts the moved names back by list ID
BB_RT=mpodman bb_build --multiarch; rc=$?
bb_final="$(grep '^build ' "$bb_dir/calls" | tail -n 1)"
for st in tools agent-build agent-claude agent-codex agent-agy; do
  assert_eq "build.sh multiarch: the image records the per-platform IDs of $st" "1" \
    "$(grep -oE -- "--label io.siloai.stage.$st=amd64@sha256:[0-9a-f]{64},arm64@sha256:[0-9a-f]{64}" <<<"$bb_final" | grep -c .)"
done
assert_eq       "build.sh multiarch: no published name is removed" "" "$(grep -E '^manifest rm ' "$bb_dir/calls" | grep -v ':building-')"
BB_EXISTING="siloai-agent-build:latest siloai-agent-claude:2.1.329 siloai-agent-codex:0.171.0 siloai-agent-agy:1.5.18 siloai-fedora:latest" \
  BB_TAG_FAIL=siloai-fedora-tools:latest BB_RT=mpodman bb_build --multiarch; rc=$?
bb_tags="$(grep '^tag ' "$bb_dir/calls")"
assert_eq       "build.sh multiarch: a failed promotion tag fails the build" "1" "$rc"
assert_contains "build.sh multiarch: the moved claude name goes back to its previous list" "$bb_tags" \
  "tag $(printf 'prev-siloai-agent-claude:2.1.329' | sha256sum | cut -d' ' -f1) siloai-agent-claude:2.1.329"
assert_contains "build.sh multiarch: so does agent-build" "$bb_tags" \
  "tag $(printf 'prev-siloai-agent-build:latest' | sha256sum | cut -d' ' -f1) siloai-agent-build:latest"
assert_absent   "build.sh multiarch: the published image name is never moved" "$bb_tags" " siloai-fedora:latest"
assert_eq       "build.sh multiarch: no published name is removed on that failure" "" \
  "$(grep -E '^(manifest rm|rmi) ' "$bb_dir/calls" | grep -v ':building-')"
assert_eq       "build.sh multiarch: every temporary name of the run is dropped after the last build" "6" \
  "$(awk '/^build / { n = NR } { l[NR] = $0 } END { for (i = n + 1; i <= NR; i++) print l[i] }' "$bb_dir/calls" | grep -cE '^manifest rm [^ ]*:building-[0-9]+-')"
# ticket-127 review round 3: every destination is read before any tag moves, so a lookup failure on a later
# destination (here the third) moves nothing
rm -f "$bb_dir/list-count"
BB_EXISTING="siloai-fedora-tools:latest siloai-agent-build:latest" BB_LIST_FAIL_AT=3 BB_RT=mpodman bb_build --multiarch; rc=$?
assert_eq       "build.sh multiarch: a failed destination lookup fails the build" "1" "$rc"
assert_eq       "build.sh multiarch: and moves no tag" "" "$(grep '^tag ' "$bb_dir/calls")"
assert_contains "build.sh multiarch: the lookup failure is named" "$(cat "$bb_dir/out")" "no tag moved"
# ticket-127 review round 3: a pre-existing name that looks like this run's temporary name survives
rm -f "$bb_dir/list-count"
BB_PREEXIST=1 BB_RT=mpodman bb_build --multiarch; rc=$?
assert_eq       "build.sh multiarch: a taken temporary name is skipped" "0" "$rc"
assert_eq       "build.sh multiarch: the pre-existing name is only probed, never built into, tagged or removed" "" \
  "$(grep -E ':building-[0-9]+-0-' "$bb_dir/calls" | grep -v '^image exists ')"
assert_eq       "build.sh multiarch: the builds use the next free name" "6" "$(grep '^build ' "$bb_dir/calls" | grep -cE -- '--manifest [^ ]*:building-[0-9]+-1-')"

# ticket-127 review P1: a clean store. The stub keeps a store of upstream images; a build with --pull=never
# fails, as podman does, when an image one of its FROM lines needs is absent, and any other policy fetches it.
# tools and the final image need the distro base, every agent stage the pinned Debian builder.
cat > "$bb_dir/cpodman" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$bb_dir/calls"
[ "\$1 \$2" != "image exists" ] || exit 1
[ "\$1" = build ] || exit 0
pull=missing target="" prev=""
for a in "\$@"; do
  case "\$a" in --pull=*) pull="\${a#--pull=}" ;; esac
  [ "\$prev" != --target ] || target="\$a"
  [ "\$prev" != --iidfile ] || echo "sha256:stub\${#a}" > "\$a"
  prev="\$a"
done
need() {
  grep -qx "\$1" "$bb_dir/store" && return 0
  [ "\$pull" != never ] || { echo "Error: \$1: image not known (--pull=never)" >&2; exit 125; }
  echo "\$1" >> "$bb_dir/store"
}
case "\$target" in
  tools|"") need distro-base ;;
  *) need pinned-debian ;;
esac
exit 0
STUB
chmod +x "$bb_dir/cpodman"
: > "$bb_dir/store"
BB_RT=cpodman bb_build --pull always; rc=$?
assert_eq       "build.sh clean store: --pull always builds every stage" "0" "$rc"
assert_eq       "build.sh clean store: both upstream images were fetched" "distro-base pinned-debian" "$(sort "$bb_dir/store" | tr '\n' ' ' | sed 's/ $//')"
echo distro-base > "$bb_dir/store"
BB_RT=cpodman bb_build --pull never; rc=$?
assert_eq       "build.sh clean store: --pull never with only the distro base still fetches the pinned builder" "0" "$rc"
assert_absent   "build.sh clean store: no build failed on an absent image" "$(cat "$bb_dir/out")" "image not known"

# ticket-127 (cron 2026-11-25/27): dl survives a slow link. The fake curl fails twice with exit 28 after a
# partial write, then completes; the fake sleep records the backoff. No network.
dlt="$(mktemp -d)"; T_TMP+=("$dlt"); mkdir -p "$dlt/bin"
cat > "$dlt/bin/curl" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$dlt/curl-calls"
n=\$(( \$(cat "$dlt/count" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$dlt/count"
out=""; prev=""; for a in "\$@"; do [ "\$prev" != -o ] || out="\$a"; prev="\$a"; done
if [ "\$n" -le "\${DLT_FAILS:-2}" ]; then printf 'part%s-' "\$n" >> "\$out"; echo "curl: (28) Operation timed out" >&2; exit 28; fi
printf 'done' >> "\$out"; exit 0
STUB
printf '#!/bin/sh\necho "$*" >> "%s/sleeps"\n' "$dlt" > "$dlt/bin/sleep"
chmod +x "$dlt/bin/curl" "$dlt/bin/sleep"
dlt_run() { rm -f "$dlt/count" "$dlt/curl-calls" "$dlt/sleeps"; printf 'stale-' > "$dlt/out"
  PATH="$dlt/bin:$PATH" bash -c '. "$1/lib/common.sh"; shift; "$@"' dlt "$REPO" "$@" 2>"$dlt/err"; }
dlt_run dl https://example.invalid/blob "$dlt/out"; rc=$?
assert_eq       "dl: two timeouts, then success" "0:3" "$rc:$(cat "$dlt/count")"
assert_eq       "dl: backs off between attempts" "10 20" "$(tr '\n' ' ' < "$dlt/sleeps" | sed 's/ $//')"
assert_eq       "dl: a stale file is never resumed; each retry resumes this download" "part1-part2-done" "$(cat "$dlt/out")"
dlt_args="$(head -n 1 "$dlt/curl-calls")"
assert_absent   "dl: no fixed --max-time" "$dlt_args" "--max-time"
for want in "--speed-limit 1024 --speed-time 120" "--connect-timeout 30" "--retry 3" "--retry-all-errors" "-C -"; do
  assert_contains "dl: curl gets $want" "$dlt_args" "$want"
done
DLT_FAILS=99 dlt_run dl https://example.invalid/blob "$dlt/out"; rc=$?
assert_eq       "dl: bounded, fails with curl's exit after SILOAI_DL_TRIES attempts" "28:4" "$rc:$(cat "$dlt/count")"
assert_contains "dl: the last failure is named" "$(cat "$dlt/err")" "download failed after 4 attempts (curl exit 28): https://example.invalid/blob"
DLT_FAILS=1 dlt_run dl_verify https://example.invalid/x "$dlt/out" "$(printf 'part1-done' | sha256sum | cut -d' ' -f1)"; rc=$?
assert_eq       "dl_verify: the pinned sha256 of the resumed file passes" "0" "$rc"
DLT_FAILS=1 dlt_run dl_verify https://example.invalid/x "$dlt/out" "$(printf 'other' | sha256sum | cut -d' ' -f1)"; rc=$?
assert_eq       "dl_verify: a wrong sha256 still fails" "1" "$rc"
assert_contains "dl_verify: mismatch message" "$(cat "$dlt/err")" "SHA256 mismatch for https://example.invalid/x"
DLT_FAILS=0 dlt_run dl_verify https://example.invalid/i.sh "$dlt/out"; rc=$?
assert_contains "dl_verify: an unpinned installer still warns" "$rc:$(cat "$dlt/err")" "0:[siloai][WARN] unpinned installer download: https://example.invalid/i.sh"
# ticket-137: dl_cached keys a verified download by its sha256 in SILOAI_DL_CACHE, so a stalled upstream (Hydra)
# cannot fail a rebuild that already has it; a corrupt cache entry is fetched again.
dlt_sha="$(printf 'part1-done' | sha256sum | cut -d' ' -f1)"
DLT_FAILS=1 SILOAI_DL_CACHE="$dlt/cache" dlt_run dl_cached https://example.invalid/blob "$dlt/out" "$dlt_sha"; rc=$?
assert_eq       "dl_cached: a miss downloads, verifies and stores by hash" "0:part1-done:part1-done" "$rc:$(cat "$dlt/out"):$(cat "$dlt/cache/$dlt_sha" 2>/dev/null)"
DLT_FAILS=99 SILOAI_DL_CACHE="$dlt/cache" dlt_run dl_cached https://example.invalid/blob "$dlt/out" "$dlt_sha"; rc=$?
assert_eq       "dl_cached: a hit survives a dead upstream without a request" "0:part1-done:" "$rc:$(cat "$dlt/out"):$(cat "$dlt/count" 2>/dev/null)"
printf 'corrupt' > "$dlt/cache/$dlt_sha"
DLT_FAILS=1 SILOAI_DL_CACHE="$dlt/cache" dlt_run dl_cached https://example.invalid/blob "$dlt/out" "$dlt_sha"; rc=$?
assert_eq       "dl_cached: a corrupt entry is downloaded again and replaced" "0:part1-done" "$rc:$(cat "$dlt/cache/$dlt_sha")"
DLT_FAILS=0 SILOAI_DL_CACHE="$dlt/cache" dlt_run dl_cached https://example.invalid/blob "$dlt/out" ""; rc=$?
assert_contains "dl_cached: refuses an unpinned download" "$rc:$(cat "$dlt/err")" "1:[siloai][WARN] dl_cached needs a sha256"
# ticket-137: uv and bun are pinned release artifacts (no installer script), verified and cached by hash.
for f in 20-uv.sh 30-bun.sh; do
  assert_contains "$f: downloads through the sha256 cache" "$(cat "$REPO/lib/$f")" 'dl_cached "'
  assert_contains "Containerfile: $f runs with the /opt/dl cache" "$(cat "$REPO/Containerfile")" "RUN --mount=type=cache,target=/opt/dl bash $f"
done
# adr-012 (ticket-147): no in-container or in-VM Nix is installed or wired up.
assert_eq       "adr-012: no Nix installer, nix.conf or devShell wrapper in the tree" "" \
  "$(cd "$REPO" && ls -d lib/45-nix.sh rootfs/etc/nix rootfs/opt/siloai/bin/silo-nix-env lib/project_nix.py 2>/dev/null)"
assert_absent   "adr-012: the Containerfile installs no Nix" "$(cat "$REPO/Containerfile")" "nix.sh"
assert_contains "adr-012: the tools stage labels images io.siloai.no-nix" \
  "$(sed -n '/AS tools$/,/^FROM tools AS siloai$/p' "$REPO/Containerfile")" 'LABEL io.siloai.no-nix="adr-012"'
assert_eq       "20-uv.sh/30-bun.sh: no installer script is fetched" "" "$(grep -nE 'astral.sh/uv/install|bun.sh/install|_INSTALLER_SHA256' "$REPO/lib/20-uv.sh" "$REPO/lib/30-bun.sh")"
assert_eq       "20-uv.sh: a sha256 per arch" "2" "$(grep -cE '^  (x86_64|aarch64)\) +sha=[0-9a-f]{64} ;;$' "$REPO/lib/20-uv.sh")"
assert_eq       "30-bun.sh: a sha256 per build" "3" "$(grep -cE 'sha=[0-9a-f]{64}' "$REPO/lib/30-bun.sh")"
# ticket-137: the npm window in the agent stages, with the agent itself exempt, and the uv window on uv tools
assert_contains "Containerfile.agents: npm release-age window in agent-build" "$(sed -n '/AS agent-build/,/^FROM agent-build AS agent-claude/p' "$REPO/Containerfile.agents")" 'ENV NPM_CONFIG_MIN_RELEASE_AGE=${NPM_MIN_RELEASE_AGE}'
# ticket-196: no npm update or funding notices in builds or sessions
assert_contains "Containerfile.agents: npm notices off in agent-build" "$(sed -n '/AS agent-build/,/^FROM agent-build AS agent-claude/p' "$REPO/Containerfile.agents")" 'NPM_CONFIG_UPDATE_NOTIFIER=false NPM_CONFIG_FUND=false'
assert_contains "Containerfile: npm notices off in the os stage" "$(sed -n '/AS os$/,/^FROM os AS tools$/p' "$REPO/Containerfile")" 'NPM_CONFIG_UPDATE_NOTIFIER=false NPM_CONFIG_FUND=false'
assert_eq       "npm_release_age_excludes: a scoped agent exempts its scope" "--min-release-age-exclude=@earendil-works/*" \
  "$(bash -c '. "$1/lib/common.sh"; npm_release_age_excludes @earendil-works/pi-coding-agent' x "$REPO")"
assert_eq       "npm_release_age_excludes: an unscoped agent exempts its name and platform packages" "--min-release-age-exclude=rulesync --min-release-age-exclude=rulesync-*" \
  "$(bash -c '. "$1/lib/common.sh"; npm_release_age_excludes rulesync' x "$REPO" | tr '\n' ' ' | sed 's/ $//')"
assert_contains "70-npm-agents.sh: installs with the excludes" "$(cat "$REPO/lib/70-npm-agents.sh")" 'npm install -g --no-fund --no-audit "${excludes[@]}" "$pkg@$version"'
assert_contains "80-uv-tools.sh: wheel-only with a release-age window" "$(cat "$REPO/lib/80-uv-tools.sh")" 'UV_SAFE=( --no-build --exclude-newer "P${SILOAI_UV_MIN_RELEASE_AGE_DAYS}D" )'
assert_contains "80-uv-tools.sh: vibe installs with the window" "$(cat "$REPO/lib/80-uv-tools.sh")" 'uv tool install --force --python 3.13 "${UV_SAFE[@]}" mistral-vibe'
# the package managers retry on slow links as well (agent-build and the os stage)
assert_contains "Containerfile.agents: apt retries in agent-build" "$(sed -n '/AS agent-build/,/^FROM agent-build AS agent-claude/p' "$REPO/Containerfile.agents")" 'Acquire::Retries "5"'
for f in Containerfile Containerfile.agents lib/10-os.sh; do
  assert_eq       "$f: every curl retries" "" "$(grep -n 'curl -fsSL' "$REPO/$f" | grep -v -- '--retry 5 --retry-all-errors --connect-timeout 30')"
done
assert_contains "10-os.sh: apt retries on Debian" "$(sed -n '/^  debian)/,/^    ;;/p' "$REPO/lib/10-os.sh")" 'Acquire::Retries "5"'
assert_contains "10-os.sh: dnf retries longer and aborts only a stall" "$(cat "$REPO/lib/10-os.sh")" "printf 'retries=20\\ntimeout=120\\nminrate=100\\n' >> /etc/dnf/dnf.conf"
assert_contains "os: Debian upgrades" "$(cat "$REPO/lib/10-os.sh")" "apt-get upgrade -y"
assert_contains "os: Fedora upgrades" "$(cat "$REPO/lib/10-os.sh")" "dnf -y upgrade --refresh"
assert_contains "os: Tumbleweed upgrades" "$(cat "$REPO/lib/10-os.sh")" "zypper --non-interactive dup"

# ticket-132: one Containerfile for the three distros. The distro picks only the base image and the os step;
# every image trusts the same CA path, which 10-os.sh links to the distro's bundle.
assert_eq       "Containerfile: no per-distro Containerfile is left" "" "$(cd "$REPO" && ls Containerfile.debian Containerfile.fedora Containerfile.tumbleweed 2>/dev/null)"
assert_contains "Containerfile: the os step runs 10-os.sh for DISTRO" "$(cat "$REPO/Containerfile")" 'bash /build-os/10-os.sh "${DISTRO}"'
assert_contains "Containerfile: one CA bundle path" "$(cat "$REPO/Containerfile")" "SSL_CERT_FILE=/etc/ssl/siloai-ca-bundle.crt"
for bb_pair in debian:/etc/ssl/certs/ca-certificates.crt fedora:/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem tumbleweed:/etc/ssl/ca-bundle.pem; do
  assert_contains "10-os.sh: ${bb_pair%%:*} links its bundle" "$(sed -n "/^  ${bb_pair%%:*})/,/^    ;;/p" "$REPO/lib/10-os.sh")" "bundle=${bb_pair#*:}"
done
assert_contains "10-os.sh: the link is the canonical path" "$(cat "$REPO/lib/10-os.sh")" 'ln -sfn "$bundle" "$CA_LINK"'
assert_contains "10-os.sh: refuses an OS_BASE of another distro" "$(cat "$REPO/lib/10-os.sh")" 'debian:debian|fedora:fedora|tumbleweed:opensuse-tumbleweed'
assert_contains "Containerfile: the image is labelled with its distro" "$(sed -n '/ AS siloai$/,$p' "$REPO/Containerfile")" 'io.siloai.distro="${DISTRO}"'
for bb_a in CLAUDE CODEX AGY; do
  assert_contains "Containerfile: $bb_a comes from its stage image through the global-ARG alias form" "$(cat "$REPO/Containerfile")" "FROM \${${bb_a}_IMAGE} AS $(printf '%s' "$bb_a" | tr '[:upper:]' '[:lower:]')-src"
done
assert_eq       "Containerfile: no agent is built in the distro file" "" "$(grep -nE 'AS agent-|70-npm-agents|35-antigravity' "$REPO/Containerfile")"
assert_eq       "Containerfile.agents: holds only the agent stages" "agent-build agent-claude agent-codex agent-agy" \
  "$(grep -oE ' AS [a-z-]+$' "$REPO/Containerfile.agents" | cut -d' ' -f3 | tr '\n' ' ' | sed 's/ $//')"

# ticket-127 review round 2: podman 5.4 reuses a cached `LABEL k=${ARG}` step when only the arg's value changed
# (measured), so a label the rebuild job reads must follow a RUN whose cache key holds the arg
lo_os="$(sed -n '/ AS os$/,/ AS tools$/p' "$REPO/Containerfile")"
lo_label="$(printf '%s\n' "$lo_os" | grep -n 'LABEL io.siloai.distro-refresh=' | cut -d: -f1)"
lo_run="$(printf '%s\n' "$lo_os" | grep -n '^RUN ' | tail -n 1 | cut -d: -f1)"
lo_arg="$(printf '%s\n' "$lo_os" | grep -n '^ARG OS_BASE$' | cut -d: -f1)"
lo_first="$(printf '%s\n' "$lo_os" | grep -n '^RUN ' | sed -n '1p' | cut -d: -f1)"
assert          "Containerfile: the refresh and OS labels follow the os stage's last RUN" test "${lo_label:-0}" -gt "${lo_run:-999}"
assert_contains "Containerfile: one LABEL carries both" "$(printf '%s\n' "$lo_os" | sed -n "$((${lo_label:-1} + 1))p")" 'io.siloai.os-base="${OS_BASE}"'
assert          "Containerfile: ARG OS_BASE is in the os stage before its package RUN" test "${lo_arg:-999}" -lt "${lo_first:-0}"
assert_contains "Containerfile: the package RUN is keyed on DISTRO_REFRESH" "$lo_os" 'echo "distro refresh: ${DISTRO_REFRESH}"'
assert_absent   "Containerfile: the final stage sets no os-base label" "$(sed -n '/ AS siloai$/,$p' "$REPO/Containerfile")" "io.siloai.os-base"

# ticket-127 review P1: the cooldown cutoff works with BSD date (macOS: -r <seconds>, no -d) and names the
# prerequisite when neither form works. Fake curl serves one packument; nothing leaves the host.
rv_dir="$(mktemp -d)"; T_TMP+=("$rv_dir")
rv_now="$(date -u +%s)"
rv_iso() { date -u -d "@$(( rv_now - $1 * 86400 ))" +%Y-%m-%dT%H:%M:%S.000Z; }
printf '{"dist-tags":{"latest":"3.0.0"},"time":{"created":"%s","modified":"%s","1.0.0":"%s","2.0.0":"%s","3.0.0":"%s","3.1.0-beta.1":"%s"}}\n' \
  "$(rv_iso 30)" "$(rv_iso 0)" "$(rv_iso 30)" "$(rv_iso 10)" "$(rv_iso 1)" "$(rv_iso 9)" > "$rv_dir/packument.json"
mkdir -p "$rv_dir/bsd" "$rv_dir/none"
printf '#!/bin/sh\ncat "%s"\n' "$rv_dir/packument.json" > "$rv_dir/bsd/curl"; cp "$rv_dir/bsd/curl" "$rv_dir/none/curl"
real_date="$(command -v date)"
cat > "$rv_dir/bsd/date" <<STUB
#!/bin/sh
# BSD date: -r <seconds>, no GNU -d
for a in "\$@"; do [ "\$a" != -d ] || { echo "date: illegal option -- d" >&2; exit 1; }; done
if [ "\$2" = -r ]; then s="\$3"; shift 3; exec "$real_date" -u -d "@\$s" "\$@"; fi
exec "$real_date" "\$@"
STUB
cat > "$rv_dir/none/date" <<STUB
#!/bin/sh
case " \$* " in *" -d "*|*" -r "*) echo "date: unsupported" >&2; exit 1 ;; esac
exec "$real_date" "\$@"
STUB
chmod +x "$rv_dir"/bsd/* "$rv_dir"/none/*
out="$(PATH="$rv_dir/bsd:$PATH" bash "$REPO/lib/resolve-agent-versions.sh" --cooldown-days 7 rulesync 2>&1)"; rc=$?
assert_eq       "resolver: with BSD date a 7-day cooldown picks the newest release at least 7 days old" "0:rulesync=2.0.0" "$rc:$out"
out="$(PATH="$rv_dir/bsd:$PATH" bash "$REPO/lib/resolve-agent-versions.sh" rulesync 2>&1)"; rc=$?
assert_eq       "resolver: without a cooldown dist-tags.latest" "0:rulesync=3.0.0" "$rc:$out"
out="$(PATH="$rv_dir/none:$PATH" bash "$REPO/lib/resolve-agent-versions.sh" --cooldown-days 7 rulesync 2>&1)"; rc=$?
assert_eq       "resolver: with neither date form the cooldown fails" "1" "$rc"
assert_contains "resolver: and names the prerequisite" "$out" "needs GNU date (-d @<seconds>) or BSD date (-r <seconds>)"

# ticket-143: Bash 3.2 support was dropped; every host script stops early on an older bash with the fix
assert_contains "bash 4: common.sh refuses an older bash" "$(cat "$REPO/lib/common.sh")" 'if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then'
assert_contains "bash 4: the resolver refuses an older bash" "$(cat "$REPO/lib/resolve-agent-versions.sh")" 'if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then'
for bb_f in build.sh org/build.sh lib/build-common.sh ../siloai-custom/build.sh lib/resolve-agent-versions.sh ../../bootstrap.sh; do
  [ -f "$REPO/$bb_f" ] || continue
  assert_absent "bash 4: $bb_f no longer claims Bash 3.2 compatibility" "$(cat "$REPO/$bb_f")" "Bash 3.2 compatible"
done
assert_contains "resolver: the cooldown date falls back to BSD date -r" "$(cat "$REPO/lib/resolve-agent-versions.sh")" '|| date -u -r "$cutoff"'

# t_nix_absent (ticket-147 review): freshness comes from the label, so a labelled image that retained a Nix
# artifact fails, an unlabelled one fails unless SILOAI_TEST_ALLOW_STALE_IMAGES=1, and only that opt-in skips.
nx_base=""
for c in siloai-agent-build:latest siloai-debian:latest; do have_image "$c" && { nx_base="$c"; break; }; done
if [ -z "$nx_base" ]; then
  skip "t_nix_absent fixtures" "no local base image (siloai-agent-build or siloai-debian)"
else
  nx_dir="$(mktemp -d)"; T_TMP+=("$nx_dir"); nx_tag="localhost/silo-test-nix-absent-$$"
  nx_build() {  # <tag suffix> <label: yes|no> <retain: wrapper|conf|none>
    local label="" run="true"
    [ "$2" = no ] || label='LABEL io.siloai.no-nix="adr-012"'
    case "$3" in
      wrapper) run='mkdir -p /opt/siloai/bin && touch /opt/siloai/bin/silo-nix-env' ;;
      conf)    run='mkdir -p /etc/nix && touch /etc/nix/nix.conf' ;;
    esac
    # WHY: the fixture base may already carry the label; an unlabelled case resets it to empty.
    printf 'FROM %s\nUSER root\nLABEL io.siloai.no-nix=""\nRUN %s\n%s\n' "$nx_base" "$run" "$label" > "$nx_dir/Containerfile"
    podman build -q --network none -t "$nx_tag-$1" "$nx_dir" >/dev/null 2>&1
  }
  # nx_counts <image> [VAR=value] — pass/fail/skip of one t_nix_absent call, in a subshell
  nx_counts() { (T_PASS=0 T_FAIL=0 T_SKIP=0; T_FAILED=(); [ -z "${2:-}" ] || export "$2"; t_nix_absent "$1" >/dev/null; echo "$T_PASS/$T_FAIL/$T_SKIP"); }
  if nx_build clean yes none && nx_build wrapper yes wrapper && nx_build conf yes conf && nx_build stale no wrapper; then
    assert_eq "t_nix_absent: a labelled clean image passes" "2/0/0" "$(nx_counts "$nx_tag-clean" SILOAI_TEST_ALLOW_STALE_IMAGES=0)"
    assert_eq "t_nix_absent: a labelled image with silo-nix-env fails" "1/1/0" "$(nx_counts "$nx_tag-wrapper" SILOAI_TEST_ALLOW_STALE_IMAGES=0)"
    assert_eq "t_nix_absent: a labelled image with /etc/nix fails, even with the stale opt-in" "1/1/0" \
      "$(nx_counts "$nx_tag-conf" SILOAI_TEST_ALLOW_STALE_IMAGES=1)"
    assert_eq "t_nix_absent: an unlabelled image with Nix fails without the opt-in" "0/2/0" "$(nx_counts "$nx_tag-stale" SILOAI_TEST_ALLOW_STALE_IMAGES=0)"
    assert_eq "t_nix_absent: only the explicit opt-in skips an unlabelled image" "0/0/1" "$(nx_counts "$nx_tag-stale" SILOAI_TEST_ALLOW_STALE_IMAGES=1)"
  else
    fail "t_nix_absent fixtures: podman build failed"
  fi
  for s in clean wrapper conf stale; do podman rmi -f "$nx_tag-$s" >/dev/null 2>&1; done
  unset -f nx_build nx_counts
fi

if [ "$base_test_standalone" = 1 ]; then
  t_summary
  exit $?
fi
