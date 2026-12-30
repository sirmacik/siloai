#!/usr/bin/env bash
# 20-custom.sh — siloai-custom-<distro> images: shipped agents + custom toolchain present.
# Standalone: bash test/20-custom.sh   (also sourced by test.sh quick)

custom_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  custom_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

# _custom_probe <image> — one container prints everything _custom_check and _custom_agents assert.
_custom_probe() {
  podman run --rm "$1" bash -lc '
    . /etc/os-release; echo "distro:$ID"
    for c in claude codex agy vibe pi gitui k9s llm plantuml pandoc rga rga-preproc csvlook dot rsvg-convert java csearch; do
      command -v "$c" >/dev/null 2>&1 && echo "have:$c"
    done
    { command -v fd || command -v fdfind; } >/dev/null 2>&1 && echo "have:fd"
    for c in rtk tokenjuice kilo opencode crush; do command -v "$c" >/dev/null 2>&1 && echo "leak:$c"; done
    [ -e /opt/siloai/lib/custom/upgrade-custom.sh ] && echo "have:upgrade-custom"
    tmux -L siloai-test new-session -d -s probe "sleep 30"
    echo "tmux:mouse=$(tmux -L siloai-test show-options -gv mouse)"
    echo "tmux:focus-events=$(tmux -L siloai-test show-options -gv focus-events)"
    echo "tmux:history-limit=$(tmux -L siloai-test show-options -gv history-limit)"
    echo "tmux:window-size=$(tmux -L siloai-test show-options -wgv -t probe:0 window-size)"
    echo "tmux:set-clipboard=$(tmux -L siloai-test show-options -sv set-clipboard)"
    tmux -L siloai-test kill-server
    for c in claude codex agy pi rulesync; do printf "ver:%s:%s\n" "$c" "$("$c" --version 2>&1 | sed -n 1p)"; done
  ' 2>/dev/null
}

# WHY: gitui and k9s are best-effort GitHub release downloads (the custom layer README.md): a failed download only
# warns, so an image may ship without them; they are reported, never required.
_custom_tools() {
  local img="$1" out="$2" c
  for c in claude codex agy vibe pi llm plantuml pandoc rga rga-preproc csvlook dot rsvg-convert java fd \
           csearch upgrade-custom; do
    assert_contains "$img has $c" "$out" "have:$c"
  done
  for c in gitui k9s; do
    case "$out" in
      *"have:$c"*) ok "$img has best-effort $c" ;;
      *) skip "$img has best-effort $c" "the release download is best-effort" ;;
    esac
  done
}

_custom_check() {
  local img="$1" distro="$2" os="$3" out="$4" c
  have_image "$img" || { skip "custom image checks ($img)" "$img not built"; return 0; }
  assert_contains "$img: distro identity" "$out" "distro:$os"
  assert_eq       "$img: io.siloai.distro label" "$distro" \
    "$(podman image inspect --format '{{index .Config.Labels "io.siloai.distro"}}' "$img")"
  _custom_tools "$img" "$out"
  t_nix_absent "$img"
  # removed tools must stay removed (kilo/opencode/crush: user decision 2026-11-16)
  for c in rtk tokenjuice kilo opencode crush; do assert_absent "$img lacks removed $c" "$out" "leak:$c"; done
  assert_contains "$img: tmux mouse enabled" "$out" "tmux:mouse=on"
  assert_contains "$img: tmux focus events enabled" "$out" "tmux:focus-events=on"
  assert_contains "$img: tmux history retained" "$out" "tmux:history-limit=100000"
  assert_contains "$img: tmux largest-client sizing" "$out" "tmux:window-size=largest"
  assert_contains "$img: tmux secure clipboard mode" "$out" "tmux:set-clipboard=external"
  _custom_agents "$img" "$distro" "$out"
}

# _custom_agents <image> <distro> <probe output> — every agent runs --version, at the labelled version for an image of the
# staged layout (ticket-127), whose core agents are the very stage images its base was built from.
_custom_agents() {
  local img="$1" distro="$2" out="$3" a want got s
  for a in claude codex agy pi rulesync; do
    got="$(printf '%s\n' "$out" | sed -n "s/^ver:$a://p")"
    want="$(podman image inspect --format "{{index .Config.Labels \"io.siloai.agent.$a.version\"}}" "$img" 2>/dev/null)"
    case "$want" in
      ""|"<no value>"|latest) assert "$img: $a --version prints a version" test -n "$(printf '%s' "$got" | grep -E '[0-9]+\.[0-9]+')" ;;
      *) assert_contains "$img: $a --version is the labelled $want" " $got " "$want" ;;
    esac
  done
  have_image "siloai-$distro:latest" || return 0
  for s in agent-claude agent-codex agent-agy; do
    want="$(podman image inspect --format "{{index .Config.Labels \"io.siloai.stage.$s\"}}" "siloai-$distro:latest" 2>/dev/null)"
    case "$want" in ""|"<no value>") continue ;; esac
    assert_eq "$img: $s is the base's stage image" "$want" \
      "$(podman image inspect --format "{{index .Config.Labels \"io.siloai.stage.$s\"}}" "$img" 2>/dev/null)"
  done
}
# WHY (ticket-134): the three images boot at the same time; the asserts then read their output in order.
cp_dir="$(mktemp -d)"; T_TMP+=("$cp_dir"); cp_pids=()
cp_specs=("siloai-custom-debian:latest debian debian" "siloai-custom-fedora:latest fedora fedora"
          "siloai-custom-tumbleweed:latest tumbleweed opensuse-tumbleweed")
for cp_spec in "${cp_specs[@]}"; do
  read -r cp_img cp_d _ <<<"$cp_spec"
  have_image "$cp_img" || continue
  _custom_probe "$cp_img" >"$cp_dir/$cp_d" & cp_pids+=("$!")
done
for cp_pid in ${cp_pids[@]+"${cp_pids[@]}"}; do wait "$cp_pid"; done
for cp_spec in "${cp_specs[@]}"; do
  read -r cp_img cp_d cp_os <<<"$cp_spec"
  _custom_check "$cp_img" "$cp_d" "$cp_os" "$(cat "$cp_dir/$cp_d" 2>/dev/null)"
done
ct_full="$(printf 'have:%s\n' claude codex agy vibe pi gitui k9s llm plantuml pandoc rga rga-preproc csvlook dot \
  rsvg-convert java fd csearch upgrade-custom)"
ct_counts() { ( T_PASS=0; T_FAIL=0; T_SKIP=0; _custom_tools probe "$1" >/dev/null; echo "$T_FAIL failed, $T_SKIP skipped" ) 2>&1; }
assert_eq "custom tools: every tool present passes" "0 failed, 0 skipped" "$(ct_counts "$ct_full")"
assert_eq "custom tools: missing best-effort gitui and k9s are permitted" "0 failed, 2 skipped" \
  "$(ct_counts "$(printf '%s\n' "$ct_full" | grep -vxE 'have:(gitui|k9s)')")"
assert_eq "custom tools: a missing required tool still fails" "1 failed, 0 skipped" \
  "$(ct_counts "$(printf '%s\n' "$ct_full" | grep -vx 'have:pandoc')")"
# WHY: pre-ticket-120 project Containerfiles and wrappers name the unsuffixed tag; it must stay Debian.
if have_image siloai-custom:latest && have_image siloai-custom-debian:latest; then
  assert_eq "siloai-custom:latest is the Debian custom image" \
    "$(podman image inspect --format '{{.Id}}' siloai-custom-debian:latest)" \
    "$(podman image inspect --format '{{.Id}}' siloai-custom:latest)"
fi

# siloai-custom/build.sh (ticket-120): --distro alone selects DISTRO, and a tag moves only after the
# built image's label and os-release match it. Stub runtime; nothing is built.
cb_script="$REPO/../siloai-custom/build.sh"
if [ -x "$cb_script" ]; then
  cb_dir="$(mktemp -d)"; T_TMP+=("$cb_dir")
  # ticket-127: version labels read CB_VERSION (empty: an unlabelled base), and --iidfile gets an ID
  cat > "$cb_dir/podman" <<'STUB'
#!/bin/bash
echo "$*" >> "$CB_CALLS"
case " $* " in
  *" --entrypoint cat "*) printf 'NAME=stub\nID=%s\n' "$CB_OS" ;;
  *io.siloai.agent.*) printf '%s\n' "${CB_VERSION-1.0.0}" ;;
  *io.siloai.stage.*) printf '%s\n' "${CB_STAGE-stub}" ;;
  " image inspect --format {{.Id}} "*) printf 'sha256:%s\n' "${CB_ID-stub}" ;;
  " manifest inspect "*-building-*) printf '{"manifests":[{"digest": "sha256:aaa1","platform":{"architecture": "amd64"}}%s]}\n' "${CB_ARM64-}" ;;
  " manifest inspect "*)
    # a stage manifest: full digests; CB_STAGE_B64 makes its arm64 image another one than the base recorded
    if [ -n "${CB_ARM64-}" ]; then
      printf '{"manifests":[{"digest": "sha256:%s","platform":{"architecture": "amd64"}},{"digest": "sha256:%s","platform":{"architecture": "arm64"}}]}\n' "$CB_A64" "${CB_STAGE_B64:-$CB_B64}"
    else printf '{"manifests":[{"digest": "sha256:%s","platform":{"architecture": "amd64"}}]}\n' "$CB_A64"; fi ;;
  " images --no-trunc "*)
    n=$(( $(cat "$CB_CALLS.list" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$CB_CALLS.list"
    [ "$n" != "${CB_LIST_FAIL_AT-}" ] || { echo "Error: fake list failure" >&2; exit 125; }
    printf 'sha256:prevcustom localhost/siloai-custom-debian:latest\nsha256:prevalias localhost/siloai-custom:latest\n' ;;
  " buildx inspect "*) printf 'Name:   %s\nDriver: %s\n' "${3:-current}" "${CB_DRIVER:-docker}" ;;
  " image exists "*) case "$3" in *-building-*-0) [ -n "${CB_PREEXIST-}" ] || exit 1 ;; *) exit 1 ;; esac ;;
  " images -a --digests "*) printf 'sha256:aaa1 idamd64\nsha256:bbb2 idarm64\n' ;;
  *" {{.Architecture}} "*" idamd64 ") printf 'amd64 %s\n' "$CB_LABEL" ;;
  *" {{.Architecture}} "*" idarm64 ") printf '%s %s\n' "${CB_ARM_ARCH-arm64}" "$CB_LABEL" ;;
  " image inspect --format "*) printf '%s\n' "$CB_LABEL" ;;
esac
prev=""; for a in "$@"; do [ "$prev" != --iidfile ] || echo "sha256:stage${#a}" > "$a"; prev="$a"; done
[ "$1" != tag ] || [ "$3" != "${CB_TAG_FAIL-}" ] || exit 125
exit 0
STUB
  chmod +x "$cb_dir/podman"
  cb_a64="$(printf 'a%.0s' $(seq 64))"; cb_b64="$(printf 'b%.0s' $(seq 64))"
  cb_ids="amd64@sha256:$cb_a64,arm64@sha256:$cb_b64"
  cb_run() { : > "$cb_dir/calls"; rm -f "$cb_dir/calls.list"; CB_CALLS="$cb_dir/calls" CB_LABEL="$1" CB_OS="$2" SILOAI_RUNTIME="$cb_dir/podman" CB_A64="$cb_a64" CB_B64="$cb_b64" \
    SILOAI_BASE_REPO="$REPO" SILOAI_BUILD_EPOCH=1795132800 bash "$cb_script" --agent-version pi=1.6.1 --agent-version rulesync=43.16.0 "${@:3}" 2>&1; }
  for cb_arg in "--build-arg DISTRO=fedora" "--build-arg=DISTRO=fedora" "--build-arg DISTRO"; do
    # shellcheck disable=SC2086
    out="$(cb_run debian debian --distro debian $cb_arg)"; rc=$?
    assert_eq       "custom build.sh: --distro debian $cb_arg refused" "2" "$rc"
    assert_contains "custom build.sh: $cb_arg message" "$out" "pass the distro with --distro"
    assert_absent   "custom build.sh: $cb_arg builds nothing" "$(cat "$cb_dir/calls")" "build "
  done
  for cb_case in "fedora debian" "debian fedora" "debian ''" "'' debian"; do
    eval "set -- $cb_case"
    out="$(cb_run "$1" "$2" --distro debian)"; rc=$?
    assert_eq       "custom build.sh: built label=${1:-none} os=${2:-none} refused for debian" "1" "$rc"
    assert_contains "custom build.sh: label=${1:-none} os=${2:-none} leaves the Debian tags" "$out" \
      "siloai-custom-debian:latest and siloai-custom:latest left unchanged"
    assert_absent   "custom build.sh: label=${1:-none} os=${2:-none} tags nothing" "$(grep '^tag ' "$cb_dir/calls")" "tag "
    assert_contains "custom build.sh: label=${1:-none} os=${2:-none} removes the refused build without pruning its parents" \
      "$(grep '^rmi ' "$cb_dir/calls")" "rmi --no-prune siloai-custom-debian:latest-building-"
  done
  out="$(cb_run debian debian --distro debian)"; rc=$?
  assert_eq       "custom build.sh: verified Debian build exits 0" "0" "$rc"
  assert_contains "custom build.sh: built into a temporary tag" "$(grep '^build ' "$cb_dir/calls")" "-t siloai-custom-debian:latest-building-"
  assert_contains "custom build.sh: Debian tag moved" "$(grep '^tag ' "$cb_dir/calls")" " siloai-custom-debian:latest"
  assert_contains "custom build.sh: compatibility tag moved" "$(grep '^tag ' "$cb_dir/calls")" " siloai-custom:latest"
  assert_contains "custom build.sh: temporary tag removed" "$(grep '^rmi ' "$cb_dir/calls")" "rmi --no-prune siloai-custom-debian:latest-building-"
  # ticket-114: a passthrough output name would bypass the verified retag.
  for cb_arg in "--tag siloai-custom:latest" "--tag=siloai-custom:latest" "-t siloai-custom:latest" \
                "-tsiloai-custom:latest" "--manifest siloai-custom:latest" "--output type=docker" "--push" \
                "--cache-to registry.example/cache" "--cache-to=registry.example/cache" \
                "-qt siloai-custom:latest" "-qtsiloai-custom:latest" "-qo type=docker"; do
    # shellcheck disable=SC2086
    out="$(cb_run fedora fedora --distro fedora $cb_arg)"; rc=$?
    assert_eq       "custom build.sh: --distro fedora $cb_arg refused" "2" "$rc"
    assert_contains "custom build.sh: $cb_arg message" "$out" "build.sh names the image itself"
    assert_eq       "custom build.sh: $cb_arg runs no build or tag" "" "$(grep -E '^(build|tag|manifest) ' "$cb_dir/calls")"
  done
  # Docker: the single-arch builds run the same builder preflight as ../siloai/build.sh
  mkdir -p "$cb_dir/dk"; ln -sf "$cb_dir/podman" "$cb_dir/dk/docker"
  cb_docker() { : > "$cb_dir/calls"; CB_CALLS="$cb_dir/calls" CB_LABEL=debian CB_OS=debian SILOAI_RUNTIME="$cb_dir/dk/docker" \
    CB_A64="$cb_a64" CB_B64="$cb_b64" SILOAI_BASE_REPO="$REPO" SILOAI_BUILD_EPOCH=1795132800 env "$@" \
    bash "$cb_script" --agent-version pi=1.6.1 --agent-version rulesync=43.16.0 --distro debian 2>&1; }
  out="$(cb_docker SILOAI_DOCKER_BUILDER=desktop-linux)"; rc=$?
  assert_eq       "custom build.sh docker: exits 0" "0" "$rc"
  assert_eq       "custom build.sh docker: every build uses the selected builder" "5 5" \
    "$(grep -c '^build ' "$cb_dir/calls") $(grep -c '^build --builder desktop-linux ' "$cb_dir/calls")"
  out="$(cb_docker CB_DRIVER=docker-container)"; rc=$?
  assert_eq       "custom build.sh docker: docker-container builder refused" "2" "$rc"
  assert_contains "custom build.sh docker: refusal names SILOAI_DOCKER_BUILDER" "$out" "SILOAI_DOCKER_BUILDER=desktop-linux"
  assert_absent   "custom build.sh docker: refused builder builds nothing" "$(cat "$cb_dir/calls")" "build "
  # ticket-127: the custom image builds FROM the base's stages, with the base's core agent versions
  out="$(cb_run debian debian --distro debian)"; rc=$?
  cb_calls="$(cat "$cb_dir/calls")"
  assert_eq       "custom build.sh: its stages, then the final image" "custom-tools agent-pi agent-rulesync acp-adapters -" \
    "$(grep '^build ' "$cb_dir/calls" | while read -r l; do t="$(printf '%s\n' "$l" | grep -o -- '--target [a-z-]*' | cut -d' ' -f2)"; printf '%s ' "${t:--}"; done | sed 's/ $//')"
  assert_contains "custom build.sh: core agents by the base's distro-neutral version tags" "$cb_calls" \
    "--build-arg CLAUDE_IMAGE=siloai-agent-claude:1.0.0 --build-arg CODEX_IMAGE=siloai-agent-codex:1.0.0 --build-arg AGY_IMAGE=siloai-agent-agy:1.0.0"
  assert_contains "custom build.sh: the private agents build on the checked distro-neutral agent builder" "$cb_calls" \
    "image inspect --format {{.Id}} siloai-agent-build:latest"
  assert_contains "custom build.sh: private agents by exact version" "$cb_calls" "--build-arg PI_VERSION=1.6.1 --build-arg RULESYNC_VERSION=43.16.0"
  assert_contains "custom build.sh: stage tags" "$cb_calls" " siloai-custom-debian-agent-pi:1.6.1"
  # ticket-139: the ACP adapters and the harness npx shim are built here, not in each project
  cb_cf="$(dirname "$cb_script")/Containerfile.custom"
  assert_contains "custom build.sh: the ACP adapter stage tag" "$cb_calls" "-debian-acp-adapters:latest"
  assert_contains "Containerfile.custom: the adapters on the agent builder" "$(cat "$cb_cf")" "FROM siloai-agent-build:latest AS acp-adapters"
  assert_contains "Containerfile.custom: the final image copies the adapters" "$(sed -n '/^FROM custom-tools AS /,$p' "$cb_cf")" "COPY --from=acp-adapters --chown=dev:dev /opt/npm-global/ /opt/npm-global/"
  assert_contains "Containerfile.custom: the final image has the npx shim" "$(sed -n '/^FROM custom-tools AS /,$p' "$cb_cf")" "COPY --chmod=755 <<'EOF' /usr/local/bin/npx"
  assert_contains "Containerfile.custom: the adapter versions are labelled" "$(cat "$cb_cf")" 'io.siloai.pi-acp.version="${PI_ACP_VERSION}"'
  assert_contains "custom build.sh: the final image names the core stage images" "$(grep '^build ' "$cb_dir/calls" | tail -n 1)" "--label io.siloai.stage.agent-claude=stub"
  assert_contains "custom build.sh: a stable timestamp" "$(grep '^build ' "$cb_dir/calls" | tail -n 1)" "--timestamp=1795132800"
  : > "$cb_dir/calls"
  CB_CALLS="$cb_dir/calls" CB_LABEL=debian CB_OS=debian SILOAI_RUNTIME="$cb_dir/podman" SILOAI_BASE_REPO="$REPO" \
    env -u SILOAI_BUILD_EPOCH -u SILOAI_STABLE_TIMESTAMP bash "$cb_script" --agent-version pi=1.6.1 --agent-version rulesync=43.16.0 --distro debian >/dev/null 2>&1
  assert_eq       "custom build.sh: by default the timestamp is Containerfile.custom's commit time" \
    "--timestamp=$(git -C "$REPO/../siloai-custom" log -1 --format=%ct -- Containerfile.custom)" "$(grep '^build ' "$cb_dir/calls" | grep -o -- '--timestamp=[0-9]*' | sort -u)"
  out="$(CB_VERSION= cb_run debian debian --distro debian)"; rc=$?
  assert_eq       "custom build.sh: a base without version labels is refused" "1" "$rc"
  assert_contains "custom build.sh: unlabelled base message" "$out" "has no exact io.siloai.agent.claude.version label"
  assert_absent   "custom build.sh: unlabelled base builds nothing" "$(cat "$cb_dir/calls")" "build "
  # ticket-127 review: a stage tag that no longer holds the image the base records (a failed or newer base
  # build, a rolled-back base) is refused, so the image never mixes the base's labels with other stages
  out="$(CB_ID=newer cb_run debian debian --distro debian)"; rc=$?
  assert_eq       "custom build.sh: a stage tag holding another image than the base records is refused" "1" "$rc"
  assert_contains "custom build.sh: mismatch message names the restore" "$out" "stage tag siloai-debian-tools:latest holds newer, but siloai-debian:latest was built from stub; restore it with:"
  assert_absent   "custom build.sh: mismatch builds nothing" "$(cat "$cb_dir/calls")" "build "
  out="$(CB_STAGE='<no value>' cb_run debian debian --distro debian)"; rc=$?
  assert_contains "custom build.sh: a base without stage labels is refused" "$rc:$out" "1:[custom] siloai-debian:latest records no io.siloai.stage.tools label"
  assert_eq       "custom build.sh: stage tags move only after the verified image" "build build build build build tag tag rmi tag tag tag tag" \
    "$(cb_run debian debian --distro debian >/dev/null; grep -oE '^(build|tag|rmi)' "$cb_dir/calls" | tr '\n' ' ' | sed 's/ $//')"
  out="$(SILOAI_BUILD_CANDIDATE=1 cb_run debian debian --distro debian)"; rc=$?
  assert_eq       "custom build.sh: a candidate is tagged siloai-custom-<distro>:candidate only" "0:tag siloai-custom-debian:candidate" \
    "$rc:$(grep '^tag ' "$cb_dir/calls" | sed 's/^tag [^ ]* /tag /')"
  out="$(cb_run debian debian --distro debian --multiarch)"; rc=$?
  assert_contains "custom build.sh: --multiarch refuses a single-platform stage" "$rc:$out" "1:[custom] stage siloai-debian-tools:latest is not an amd64+arm64 manifest"
  cb_arm=',{"digest": "sha256:bbb2","platform":{"architecture": "arm64"}}'
  out="$(CB_ARM64="$cb_arm" CB_STAGE="$cb_ids" cb_run debian debian --distro debian --multiarch)"; rc=$?
  assert_eq       "custom build.sh: --multiarch builds on two-platform stage manifests" "0" "$rc"
  assert_contains "custom build.sh: --multiarch labels the image with the verified per-platform stage IDs" \
    "$(grep '^build ' "$cb_dir/calls" | tail -n 1)" "--label io.siloai.stage.agent-claude=$cb_ids"
  assert_eq       "custom build.sh: --multiarch removes no published name" "" \
    "$(grep -E '^manifest rm (siloai-custom-debian|siloai-custom):latest$' "$cb_dir/calls")"
  # ticket-127 review round 2: a base rolled back to an older manifest while the newer stage tags stay. Its
  # label names the older arm64 image, so the build is refused before anything is built.
  out="$(CB_ARM64="$cb_arm" CB_STAGE="$cb_ids" CB_STAGE_B64="$(printf 'c%.0s' $(seq 64))" cb_run debian debian --distro debian --multiarch)"; rc=$?
  assert_eq       "custom build.sh: --multiarch refuses stage tags newer than the selected base" "1" "$rc"
  assert_contains "custom build.sh: that refusal names both identities" "$out" \
    "stage tag siloai-debian-tools:latest holds amd64@sha256:$cb_a64,arm64@sha256:$(printf 'c%.0s' $(seq 64)), but siloai-debian:latest was built from $cb_ids"
  assert_absent   "custom build.sh: and builds nothing" "$(cat "$cb_dir/calls")" "build "
  out="$(CB_ARM64="$cb_arm" CB_STAGE=stub cb_run debian debian --distro debian --multiarch)"; rc=$?
  assert_eq       "custom build.sh: --multiarch refuses a base without per-platform stage labels" "1" "$rc"
  assert_contains "custom build.sh: that refusal says why" "$out" "records no per-platform io.siloai.stage.tools label"
  # ticket-127 review round 2: a failed tag keeps the published names; the ones moved go back by list ID
  out="$(CB_ARM64="$cb_arm" CB_STAGE="$cb_ids" CB_TAG_FAIL=siloai-custom:latest cb_run debian debian --distro debian --multiarch)"; rc=$?
  assert_eq       "custom build.sh: --multiarch fails when a promotion tag fails" "1" "$rc"
  assert_contains "custom build.sh: the name already moved goes back to its previous list" "$(grep '^tag ' "$cb_dir/calls")" "tag prevcustom siloai-custom-debian:latest"
  assert_eq       "custom build.sh: no published name is removed on that failure" "" \
    "$(grep -E '^(manifest rm|rmi)( .*)? (siloai-custom-debian|siloai-custom):latest$' "$cb_dir/calls")"
  # ticket-127 review round 3: both destinations are read before any tag moves; a lookup failure on the later
  # one (the siloai-custom:latest alias) moves nothing
  out="$(CB_ARM64="$cb_arm" CB_STAGE="$cb_ids" CB_LIST_FAIL_AT=2 cb_run debian debian --distro debian --multiarch)"; rc=$?
  assert_eq       "custom build.sh: --multiarch fails on a failed destination lookup" "1" "$rc"
  assert_eq       "custom build.sh: and moves no published tag" "" "$(grep -E '^tag [^ ]+ (siloai-custom-debian|siloai-custom):latest$' "$cb_dir/calls")"
  assert_contains "custom build.sh: the lookup failure is named" "$out" "cannot read what siloai-custom:latest names now; no tag moved"
  # ticket-127 review round 3: a pre-existing name that looks like this run's temporary name survives
  cb_taken() { grep -E 'siloai-custom-debian:latest-building-[0-9]+-0( |$)' "$cb_dir/calls" | grep -v '^image exists '; }
  out="$(CB_PREEXIST=1 cb_run debian debian --distro debian)"; rc=$?
  assert_eq       "custom build.sh: a taken temporary name is skipped" "0" "$rc"
  assert_eq       "custom build.sh: the pre-existing name is only probed, never built, tagged or removed" "" "$(cb_taken)"
  assert_contains "custom build.sh: the build uses the next free name" "$(grep '^build ' "$cb_dir/calls" | tail -n 1)" "-t siloai-custom-debian:latest-building-"
  assert_contains "custom build.sh: cleanup is rmi --no-prune of its own temporary tag" "$(grep '^rmi ' "$cb_dir/calls")" "rmi --no-prune siloai-custom-debian:latest-building-"
  out="$(CB_ARM64="$cb_arm" CB_STAGE="$cb_ids" CB_PREEXIST=1 cb_run debian debian --distro debian --multiarch)"; rc=$?
  assert_eq       "custom build.sh --multiarch: a taken temporary name is skipped" "0" "$rc"
  assert_eq       "custom build.sh --multiarch: the pre-existing name is only probed, never built, tagged or removed" "" "$(cb_taken)"
  assert_contains "custom build.sh --multiarch: the build uses the next free name" "$(grep '^build ' "$cb_dir/calls" | tail -n 1)" "--manifest siloai-custom-debian:latest-building-"
  assert_eq       "custom build.sh --multiarch: only its own temporary list name is removed" "" \
    "$(grep -E '^(manifest rm|rmi) ' "$cb_dir/calls" | grep -vE ' siloai-custom-debian:latest-building-[0-9]+-[1-9]$')"
  # ticket-127 review P1: both entries of the built manifest are checked by their own image ID and platform
  assert_contains "custom build.sh: --multiarch checks the arm64 entry under its platform" "$(cat "$cb_dir/calls")" \
    "run --rm --network=none --platform linux/arm64 --entrypoint cat idarm64 /etc/os-release"
  assert_contains "custom build.sh: --multiarch checks the amd64 entry" "$(cat "$cb_dir/calls")" "--platform linux/amd64 --entrypoint cat idamd64"
  assert_eq       "custom build.sh: --multiarch moves no tag with rmi -f" "" "$(grep -E '^rmi( .*)? -f' "$cb_dir/calls")"
  out="$(CB_ARM64="$cb_arm" CB_STAGE="$cb_ids" CB_ARM_ARCH=amd64 cb_run debian debian --distro debian --multiarch)"; rc=$?
  assert_eq       "custom build.sh: --multiarch refuses an arm64 entry whose config is another platform" "1" "$rc"
  assert_contains "custom build.sh: that refusal names the entry" "$out" "its arm64 entry (idarm64) has architecture and label 'amd64 debian'"
  assert_eq       "custom build.sh: and tags nothing" "" "$(grep '^tag ' "$cb_dir/calls")"
  for cb_arg in "--agent-version claude=2.1.329" "--target custom-tools" "--iidfile=/tmp/x"; do
    # shellcheck disable=SC2086
    out="$(cb_run debian debian --distro debian $cb_arg)"; rc=$?
    assert_eq "custom build.sh: $cb_arg refused" "2" "$rc"
    assert_absent "custom build.sh: $cb_arg builds nothing" "$(cat "$cb_dir/calls")" "build "
  done
  # B-F2: a passthrough cannot replace a verified core stage or version, and a private agent version in
  # either --build-arg form is validated and becomes the one version the stage tag and build name
  for cb_arg in "--build-arg CLAUDE_IMAGE=evil:latest" "--build-arg=CODEX_IMAGE=evil:latest" "--build-arg AGY_IMAGE" \
                "--build-arg CLAUDE_VERSION=9.9.9" "--build-arg=AGY_VERSION=9.9.9" "--build-arg PI_VERSION" \
                "--build-arg=PI_VERSION=1.5.0;x" "--build-arg-file=/tmp/args"; do
    # shellcheck disable=SC2086
    out="$(cb_run debian debian --distro debian $cb_arg)"; rc=$?
    assert_eq     "custom build.sh: $cb_arg refused" "2" "$rc"
    assert_absent "custom build.sh: $cb_arg builds nothing" "$(cat "$cb_dir/calls")" "build "
  done
  for cb_arg in "--build-arg=PI_VERSION=1.5.0" "--build-arg PI_VERSION=1.5.0"; do
    # shellcheck disable=SC2086
    out="$(cb_run debian debian --distro debian $cb_arg)"; rc=$?
    assert_eq       "custom build.sh: $cb_arg exits 0" "0" "$rc"
    assert_contains "custom build.sh: $cb_arg names the pi stage tag" "$(grep '^tag ' "$cb_dir/calls")" "-debian-agent-pi:1.5.0"
    assert_eq       "custom build.sh: $cb_arg is the only PI_VERSION of every build" "$(grep -c '^build ' "$cb_dir/calls")" \
      "$(grep '^build ' "$cb_dir/calls" | grep -c -- '--build-arg PI_VERSION=1.5.0 ')"
    assert_absent   "custom build.sh: $cb_arg leaves no other PI_VERSION" "$(grep '^build ' "$cb_dir/calls")" "PI_VERSION=1.6.1"
  done
  # B-F4: a release published between two API calls cannot pair the old tag (the cache key) with the new
  # asset; each fake releases/latest call answers the next release
  rb_dir="$(mktemp -d)"; T_TMP+=("$rb_dir"); mkdir -p "$rb_dir/bin" "$rb_dir/dl" "$rb_dir/inst"
  for rb_v in v1 v2 v3; do
    mkdir -p "$rb_dir/src-$rb_v"; echo "$rb_v" > "$rb_dir/src-$rb_v/tool"
    tar -czf "$rb_dir/$rb_v.tgz" -C "$rb_dir/src-$rb_v" tool
  done
  cat > "$rb_dir/bin/curl" <<'STUB'
#!/bin/bash
url=""; out=""; prev=""
for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; [ "$prev" != -o ] || out="$a"; prev="$a"; done
case "$url" in
  https://api.github.com/*)
    n=$(( $(cat "$RB_DIR/api-calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$RB_DIR/api-calls"
    printf '{"tag_name": "v%s", "assets": [{"name": "tool-linux.tar.gz", "browser_download_url": "https://dl.test/v%s/tool-linux.tar.gz", "digest": "sha256:%s"}]}\n' \
      "$n" "$n" "$(sha256sum "$RB_DIR/v$n.tgz" | cut -d' ' -f1)" ;;
  https://dl.test/*) v="${url#https://dl.test/}"; cp "$RB_DIR/${v%%/*}.tgz" "$out" ;;
  *) exit 22 ;;
esac
STUB
  chmod +x "$rb_dir/bin/curl"
  out="$(PATH="$rb_dir/bin:$PATH" RB_DIR="$rb_dir" SILOAI_LIB="$REPO/lib" bash -c '
    . "$1"; INST="$2"; DL="$3"; install_bin() { cp "$1" "$INST/$2"; }
    fetch_tar_bin acme/tool "tool-linux\.tar\.gz" tool' _ \
    "$(dirname "$cb_script")/lib/60-release-bins.sh" "$rb_dir/inst" "$rb_dir/dl" 2>&1)"; rc=$?
  assert_eq       "release bins: the fetch succeeds" "0" "$rc"
  assert_eq       "release bins: one releases/latest request answers tag, asset and digest" "1" "$(cat "$rb_dir/api-calls" 2>/dev/null)"
  assert_eq       "release bins: the cache key names the release that was downloaded" "v1" "$(tar -xzOf "$rb_dir/dl/tool-v1.tgz" tool 2>/dev/null)"
  assert_eq       "release bins: the installed binary is that release" "v1" "$(cat "$rb_dir/inst/tool" 2>/dev/null)"
  mkdir -p "$rb_dir/src-stale"; echo stale > "$rb_dir/src-stale/tool"
  tar -czf "$rb_dir/dl/tool-v1.tgz" -C "$rb_dir/src-stale" tool; rm -f "$rb_dir/api-calls" "$rb_dir/inst/tool"
  out="$(PATH="$rb_dir/bin:$PATH" RB_DIR="$rb_dir" SILOAI_LIB="$REPO/lib" bash -c '
    . "$1"; INST="$2"; DL="$3"; install_bin() { cp "$1" "$INST/$2"; }
    fetch_tar_bin acme/tool "tool-linux\.tar\.gz" tool' _ \
    "$(dirname "$cb_script")/lib/60-release-bins.sh" "$rb_dir/inst" "$rb_dir/dl" 2>&1)"; rc=$?
  assert_eq       "release bins: a mismatching warm cache is refetched" "0" "$rc"
  assert_contains "release bins: the mismatch is reported" "$out" "does not match the release digest"
  assert_eq       "release bins: the cache is replaced by the verified archive" "$(sha256sum < "$rb_dir/v1.tgz")" \
    "$(sha256sum < "$rb_dir/dl/tool-v1.tgz")"
  assert_eq       "release bins: the verified release is installed, not the stale cache" "v1" "$(cat "$rb_dir/inst/tool" 2>/dev/null)"
  assert_eq       "release bins: no partial download is left in the cache" "tool-v1.tgz" "$(ls -A "$rb_dir/dl" | paste -sd ' ')"
  tar -czf "$rb_dir/dl/tool-v1.tgz" -C "$rb_dir/src-stale" tool; rm -f "$rb_dir/api-calls" "$rb_dir/inst/tool"
  printf '#!/bin/sh\nexit 1\n' > "$rb_dir/bin/mv"; chmod +x "$rb_dir/bin/mv"
  # WHY: a caller in a list (fetch_tar_bin ... || ...) suppresses errexit inside it, so the check cannot rely on errexit.
  out="$(PATH="$rb_dir/bin:$PATH" RB_DIR="$rb_dir" SILOAI_LIB="$REPO/lib" bash -c '
    . "$1"; INST="$2"; DL="$3"; install_bin() { cp "$1" "$INST/$2"; }
    fetch_tar_bin acme/tool "tool-linux\.tar\.gz" tool || exit 1' _ \
    "$(dirname "$cb_script")/lib/60-release-bins.sh" "$rb_dir/inst" "$rb_dir/dl" 2>&1)"; rc=$?
  rm -f "$rb_dir/bin/mv"
  assert_eq       "release bins: a failed cache replacement fails the fetch" "1" "$rc"
  assert_contains "release bins: the failed replacement is reported" "$out" "cannot replace"
  assert_eq       "release bins: the stale archive is not extracted" "absent" "$(cat "$rb_dir/inst/tool" 2>/dev/null || echo absent)"
  assert_eq       "release bins: the failed replacement leaves no partial download" "tool-v1.tgz" "$(ls -A "$rb_dir/dl" | paste -sd ' ')"
  # B-F1: 62-llm.sh fixes the mode and owner of what it installed only, never the base's uv tool venvs
  ul_dir="$(mktemp -d)"; T_TMP+=("$ul_dir"); mkdir -p "$ul_dir/bin"
  printf '#!/bin/bash\necho "$(basename "$0") $*" >> "$UL_CALLS"\n' > "$ul_dir/bin/chmod"
  cp "$ul_dir/bin/chmod" "$ul_dir/bin/chown"; printf '#!/bin/sh\nexit 0\n' > "$ul_dir/bin/id"; cp "$ul_dir/bin/id" "$ul_dir/bin/llm"
  cat > "$ul_dir/bin/uv" <<'STUB'
#!/bin/bash
for a in "$@"; do case "$a" in llm|csvkit) mkdir -p "$UV_TOOL_DIR/$a/bin"; touch "$UV_TOOL_DIR/$a/bin/$a" ;; esac; done
[ -z "${UL_PYTHON-}" ] || mkdir -p "$UV_PYTHON_INSTALL_DIR/cpython-3.13"
touch "$UV_TOOL_DIR/.lock"
STUB
  chmod +x "$ul_dir/bin/"*
  ul_run() { # ul_run <root> [env...] — 62-llm.sh against a base uv root that holds mistral-vibe
    : > "$ul_dir/calls"; mkdir -p "$1/tools/mistral-vibe/bin"
    env PATH="$ul_dir/bin:$PATH" UL_CALLS="$ul_dir/calls" SILOAI_LIB="$REPO/lib" SILOAI_UV_ROOT="$1" \
      SILOAI_UV_BIN_DIR="$ul_dir/usrbin" "${@:2}" bash "$(dirname "$cb_script")/lib/62-llm.sh" 2>&1; }
  out="$(ul_run "$ul_dir/r1")"; rc=$?
  assert_eq       "62-llm: exits 0" "0" "$rc"
  assert_contains "62-llm: the llm venv is made readable" "$(cat "$ul_dir/calls")" "chmod -R a+rX $ul_dir/r1/tools/llm"
  assert_contains "62-llm: the llm venv goes to dev" "$(cat "$ul_dir/calls")" "chown -R dev:dev $ul_dir/r1/tools/llm"
  assert_absent   "62-llm: the base's mistral-vibe venv is never touched" "$(cat "$ul_dir/calls")" "mistral-vibe"
  assert_eq       "62-llm: no recursive pass over the uv root or the tool directory" "" \
    "$(grep -E -- "-R( dev:dev| a\+rX)?( [^ ]+)* $ul_dir/r1(/tools)?( |$)" "$ul_dir/calls")"
  assert_contains "62-llm: uv's tool lock stays dev's" "$(cat "$ul_dir/calls")" "chown dev:dev $ul_dir/r1/tools/.lock"
  assert_absent   "62-llm: the base's uv python is not touched" "$(cat "$ul_dir/calls")" "$ul_dir/r1/python"
  out="$(ul_run "$ul_dir/r2" UL_PYTHON=1)"; rc=$?
  assert_contains "62-llm: a uv python this script installed goes to dev" "$rc:$(cat "$ul_dir/calls")" "chown -R dev:dev $ul_dir/r2/tools/llm"
  assert_contains "62-llm: that python is included" "$(grep '^chown -R' "$ul_dir/calls")" "$ul_dir/r2/python"
  mkdir -p "$ul_dir/r3/python/cpython-3.13"
  out="$(ul_run "$ul_dir/r3" UL_PYTHON=1)"
  assert_absent   "62-llm: a uv python the base installed is not" "$(cat "$ul_dir/calls")" "$ul_dir/r3/python"
  out="$(cb_run fedora fedora --distro fedora)"; rc=$?
  assert_eq       "custom build.sh: verified Fedora build exits 0" "0" "$rc"
  assert_absent   "custom build.sh: Fedora never moves siloai-custom:latest" "$(grep '^tag ' "$cb_dir/calls")" " siloai-custom:latest"
  out="$(cb_run tumbleweed opensuse-tumbleweed --distro tumbleweed)"; rc=$?
  assert_eq       "custom build.sh: verified Tumbleweed build exits 0" "0" "$rc"
  assert_absent   "custom build.sh: Tumbleweed never moves siloai-custom:latest" "$(grep '^tag ' "$cb_dir/calls")" " siloai-custom:latest"
fi

if [ "$custom_test_standalone" = 1 ]; then
  t_summary
  exit $?
fi
