#!/usr/bin/env bash
# 46-stacks.sh — stacks.d drop-in stacks, pinned mise and the pi baseline helper (ticket-145, adr-012).
# `silo build` against a fake podman (test/fixtures/fake-stack-runtime.py): stack lookup order, lazy build,
# skip when io.siloai.stack.hash and io.siloai.stack.parent match, rebuild when either changes, chained
# stacks parents first, cycle and depth limits; static checks of the mise pin, shellcheck and the template.
# Offline; no image is built.
# Standalone: bash test/46-stacks.sh   (also sourced by test.sh quick)

st_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  st_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

st_root="$(mktemp -d)"; T_TMP+=("$st_root")
st_root="$(cd "$st_root" && pwd -P)"
st_host="$st_root/host"; st_proj="$st_root/proj"; st_state="$st_root/rt"
st_tag="silo-stackfix-$(printf '%s' "$st_proj" | sha256sum | cut -d' ' -f1)"
st_user="$st_host/.config/silo/stacks.d"; st_repo="$st_root/repo-stacks"
mkdir -p "$st_user" "$st_repo" "$st_proj/.silo" "$st_state/bin"
ln -s "$REPO/test/fixtures/fake-stack-runtime.py" "$st_state/bin/podman"
printf 'version: 1\nname: stackfix\nworkspace: cwd\ndistro: debian\n' > "$st_proj/.silo/silo.yaml"
chmod 700 "$st_proj/.silo"; chmod 600 "$st_proj/.silo/silo.yaml"
cat > "$st_state/images.json" <<'EOF'
{"siloai-debian:latest": {"id": "base-1", "labels": {"io.siloai.distro": "debian", "io.siloai.managed": "true"}},
 "siloai-fedora:latest": {"id": "fedora-1", "labels": {"io.siloai.distro": "fedora"}},
 "siloai-org-acme-debian:latest": {"id": "org-1", "labels": {"io.siloai.distro": "debian"}}}
EOF

# st_build [--context-only] — silo build's Python entry with the fake runtime; HOME is the fixture host.
st_build() {
  (cd "$st_proj" && env -u XDG_CONFIG_HOME HOME="$st_host" SILOAI_STACKS_DIR="$st_repo" FAKE_RT_STATE="$st_state" SILOAI_PODMAN_REMOTE=0 \
     "$REPO/dist/silo-core" project_image --start . --runtime "$st_state/bin/podman" "$@" 2>&1)
}
st_from() { printf 'FROM %s\n' "$1" > "$st_proj/.silo/Containerfile"; chmod 600 "$st_proj/.silo/Containerfile"; }
st_builds() { grep -cE "^siloai-stack-$1:building-[0-9a-f]+$" "$st_state/builds" 2>/dev/null || true; }
st_label() { jq -r --arg i "siloai-stack-$1:latest" --arg k "$2" '.[$i].labels[$k] // ""' "$st_state/images.json"; }

# --- lookup and context ---------------------------------------------------------------------------------
printf 'FROM siloai-debian:latest\nRUN echo repo\n' > "$st_repo/t1.Containerfile"
st_from siloai-stack-t1:latest
out="$(st_build --context-only)"; rc=$?
assert_eq       "context: exit 0" "0" "$rc"
assert_contains "context: configured stacks dir used when the user dir has no file" "$out" \
  "stack: siloai-stack-t1:latest $st_repo/t1.Containerfile"
assert_eq       "context: nothing built" "" "$(cat "$st_state/builds" 2>/dev/null)"
assert_eq       "context: build-info records the stack hash" "$(sha256sum < "$st_repo/t1.Containerfile" | cut -d' ' -f1)" \
  "$(jq -r '.stacks[0].sha256' "$st_proj/.silo/build/build-info.json")"
assert_eq       "context: build-info records the parent" "siloai-debian:latest" \
  "$(jq -r '.stacks[0].parent' "$st_proj/.silo/build/build-info.json")"
printf 'FROM siloai-debian:latest\nRUN echo user\n' > "$st_user/t1.Containerfile"
out="$(st_build --context-only)"
assert_contains "lookup: ~/.config/silo/stacks.d wins" "$out" "stack: siloai-stack-t1:latest $st_user/t1.Containerfile"
rm "$st_user/t1.Containerfile"
printf 'FROM siloai-debian:latest\nRUN echo stow\n' > "$st_root/t1-target"
ln -s "$st_root/t1-target" "$st_user/t1.Containerfile"
out="$(st_build --context-only)"; rc=$?
assert_eq       "lookup: a Stow-linked stack file is accepted" "0" "$rc"
assert_contains "lookup: the link target is read" "$out" "stack: siloai-stack-t1:latest $st_root/t1-target"
rm "$st_user/t1.Containerfile"
st_from siloai-stack-nosuch:latest
out="$(st_build --context-only)"; rc=$?
assert_eq       "missing stack: exit 2" "2" "$rc"
assert_contains "missing stack: names the file and the search path" "$out" \
  "siloai-stack-nosuch:latest has no nosuch.Containerfile (searched: $st_user, $st_repo)"

# --- lazy build and freshness ---------------------------------------------------------------------------
st_from siloai-stack-t1:latest
out="$(st_build)"; rc=$?
assert_eq       "build: exit 0" "0" "$rc"
assert_contains "build: says why the stack is built" "$out" "stack t1: not built; building siloai-stack-t1:latest"
assert_eq       "build: stack built once" "1" "$(st_builds t1)"
assert_eq       "build: hash label is the file's sha256" "$(sha256sum < "$st_repo/t1.Containerfile" | cut -d' ' -f1)" "$(st_label t1 io.siloai.stack.hash)"
assert_eq       "build: parent label is the parent's image ID" "base-1" "$(st_label t1 io.siloai.stack.parent)"
assert_eq       "build: project image built after the stack" "siloai-stack-t1:building $st_tag:building" \
  "$(sed 's/-[0-9a-f]*$//' "$st_state/builds" | tr '\n' ' ' | sed 's/ $//')"
assert          "build: stack built with an empty context" \
  bash -c 'grep "^build .*-t siloai-stack-t1:building-" "$1" | grep " /[^ ]*silo-stack-[^ /]*/context$" >/dev/null' _ "$st_state/calls"
assert          "build: stack built from its resolved copy, with --pull=never" \
  grep -q "^build --pull=never -f /[^ ]*/silo-stack-[^ /]*/Containerfile -t siloai-stack-t1:building-" "$st_state/calls"
# WHY (ticket-207): a FROM-only stack declares no ARG SILO_DISTRO, so the build does not pass it
assert_eq       "build: FROM-only stack gets no SILO_DISTRO build arg" "0" \
  "$(grep '^build .*-t siloai-stack-t1:building-' "$st_state/calls" | grep -c -- '--build-arg SILO_DISTRO=')"
# ticket-166: stack and project builds both run with podman's mounts.conf injection off
assert_eq       "build: every build passes --default-mounts-file=/dev/null" "$(grep -c '^build ' "$st_state/calls")" \
  "$(grep -c '^--default-mounts-file=/dev/null build$' "$st_state/globals" 2>/dev/null)"
assert_eq       "build: stack and project builds counted" "2" "$(grep -c '^build ' "$st_state/calls")"
out="$(st_build)"; rc=$?
assert_eq       "unchanged: exit 0" "0" "$rc"
assert_eq       "unchanged: stack not rebuilt" "1" "$(st_builds t1)"
assert_absent   "unchanged: no stack build message" "$out" "building siloai-stack-t1"
printf 'FROM siloai-debian:latest\nRUN echo repo v2\n' > "$st_repo/t1.Containerfile"
out="$(st_build)"
assert_contains "file changed: rebuilt with the reason" "$out" "stack t1: t1.Containerfile changed"
assert_eq       "file changed: second build" "2" "$(st_builds t1)"
jq '."siloai-debian:latest".id = "base-2"' "$st_state/images.json" > "$st_state/i" && mv "$st_state/i" "$st_state/images.json"
out="$(st_build)"
assert_contains "parent changed: rebuilt with the reason" "$out" "stack t1: parent siloai-debian:latest changed"
assert_eq       "parent changed: third build" "3" "$(st_builds t1)"
assert_eq       "parent changed: label follows the new parent" "base-2" "$(st_label t1 io.siloai.stack.parent)"
out="$(st_build)"
assert_eq       "parent changed: then current again" "3" "$(st_builds t1)"

# --- chains, cycles, depth, distro, missing parent, organisation root ----------------------------------
printf 'FROM siloai-stack-t1:latest\nRUN echo t2\n' > "$st_repo/t2.Containerfile"
jq '."siloai-debian:latest".id = "base-3"' "$st_state/images.json" > "$st_state/i" && mv "$st_state/i" "$st_state/images.json"
st_from siloai-stack-t2:latest
out="$(st_build)"; rc=$?
assert_eq       "chain: exit 0" "0" "$rc"
assert_eq       "chain: parent stack rebuilt first" "siloai-stack-t1:building siloai-stack-t2:building" \
  "$(tail -n 3 "$st_state/builds" | sed -n '1,2p' | sed 's/-[0-9a-f]*$//' | tr '\n' ' ' | sed 's/ $//')"
assert_eq       "chain: child's parent label is the parent stack's ID" \
  "$(jq -r '."siloai-stack-t1:latest".id' "$st_state/images.json")" "$(st_label t2 io.siloai.stack.parent)"
# A multistage stack: an earlier stage copies from another stack; the final stage follows a stage name.
printf 'FROM siloai-stack-t1:latest AS tex\nFROM siloai-debian:latest AS base\nFROM base\nCOPY --from=tex /x /x\n' \
  > "$st_repo/m1.Containerfile"
st_from siloai-stack-m1:latest
out="$(st_build --context-only)"
assert_contains "multistage: the earlier-stage stack is resolved" "$out" "stack: siloai-stack-t1:latest"
assert_eq       "multistage: dependency listed before the dependent" "siloai-stack-t1:latest siloai-stack-m1:latest" \
  "$(jq -r '[.stacks[].image] | join(" ")' "$st_proj/.silo/build/build-info.json")"
assert_eq       "multistage: final base follows the stage name" "siloai-debian:latest" \
  "$(jq -r '.stacks[-1].parent' "$st_proj/.silo/build/build-info.json")"
assert_eq       "multistage: every external FROM is an input" "siloai-stack-t1:latest siloai-debian:latest" \
  "$(jq -r '.stacks[-1].inputs | join(" ")' "$st_proj/.silo/build/build-info.json")"
out="$(st_build)"; rc=$?
assert_eq       "multistage: exit 0" "0" "$rc"
assert_eq       "multistage: dependent built once" "1" "$(st_builds m1)"
assert_eq       "multistage: parent label is the final base's ID" "base-3" "$(st_label m1 io.siloai.stack.parent)"
assert          "multistage: inputs label recorded" test -n "$(st_label m1 io.siloai.stack.inputs)"
t1_builds="$(st_builds t1)"
printf 'FROM siloai-debian:latest\nRUN echo repo v3\n' > "$st_repo/t1.Containerfile"
out="$(st_build)"
assert_eq       "multistage: changed earlier-stage stack rebuilt" "$((t1_builds + 1))" "$(st_builds t1)"
assert_contains "multistage: dependent rebuilt because an input changed" "$out" "stack m1: an input image changed"
assert_eq       "multistage: dependent rebuilt once more" "2" "$(st_builds m1)"
out="$(st_build)"
assert_eq       "multistage: then current again" "2" "$(st_builds m1)"
printf 'FROM siloai-stack-c2:latest\n' > "$st_repo/c1.Containerfile"
printf 'FROM siloai-stack-c1:latest\n' > "$st_repo/c2.Containerfile"
st_from siloai-stack-c1:latest
out="$(st_build --context-only)"; rc=$?
assert_eq       "cycle: exit 2" "2" "$rc"
assert_contains "cycle: names the loop" "$out" "stack cycle: c1 -> c2 -> c1"
for n in 0 1 2 3 4 5 6 7 8 9; do printf 'FROM siloai-stack-d%s:latest\n' "$((n + 1))" > "$st_repo/d$n.Containerfile"; done
printf 'FROM siloai-debian:latest\n' > "$st_repo/d10.Containerfile"
st_from siloai-stack-d0:latest
out="$(st_build --context-only)"; rc=$?
assert_eq       "depth: exit 2" "2" "$rc"
assert_contains "depth: bounded" "$out" "is deeper than 8"
printf 'FROM siloai-fedora:latest\n' > "$st_repo/fed.Containerfile"
st_from siloai-stack-fed:latest
out="$(st_build --context-only)"; rc=$?
assert_eq       "distro: a stack on another distro is refused" "2" "$rc"
assert_contains "distro: names the stack file" "$out" "$st_repo/fed.Containerfile: FROM siloai-fedora:latest is a fedora image"
# WHY: a stack's legacy `FROM siloai-custom:latest` (Debian) means the selected distro's custom image; the stack
# must be built from that resolved text, or its checks and parent label would describe another image.
jq '. + {"siloai-custom:latest": {"id": "legacy-debian", "labels": {"io.siloai.distro": "debian"}},
         "siloai-custom-fedora:latest": {"id": "custom-fedora", "labels": {"io.siloai.distro": "fedora"}}}' \
  "$st_state/images.json" > "$st_state/i" && mv "$st_state/i" "$st_state/images.json"
printf 'FROM siloai-custom:latest\nRUN echo legacy\n' > "$st_repo/legacy.Containerfile"
sed -i 's/^distro: debian$/distro: fedora/' "$st_proj/.silo/silo.yaml"
st_from siloai-stack-legacy:latest
out="$(st_build)"; rc=$?
assert_eq       "legacy FROM: exit 0" "0" "$rc"
assert_eq       "legacy FROM: built from the distro's custom image, not the Debian alias" \
  "siloai-stack-legacy:building siloai-custom-fedora:latest" "$(grep '^siloai-stack-legacy:building-' "$st_state/froms" | sed 's/:building-[0-9a-f]* / /; s/^\(siloai-stack-legacy\)/\1:building/')"
assert_eq       "legacy FROM: parent label is that image's ID" "custom-fedora" "$(st_label legacy io.siloai.stack.parent)"
assert_eq       "legacy FROM: the stack carries the selected distro" "fedora" "$(st_label legacy io.siloai.distro)"
assert_eq       "legacy FROM: the stack file itself is unchanged" 'FROM siloai-custom:latest' "$(head -n1 "$st_repo/legacy.Containerfile")"
sed -i 's/^distro: fedora$/distro: debian/' "$st_proj/.silo/silo.yaml"
# N2: a stack on an unlabelled base that runs another distro must not publish the shared stack tag.
jq '. + {"foreign:latest": {"id": "foreign-1", "labels": {"fake.os-release-id": "fedora"}}}' \
  "$st_state/images.json" > "$st_state/i" && mv "$st_state/i" "$st_state/images.json"
printf 'FROM foreign:latest\nRUN echo poison\n' > "$st_repo/poison.Containerfile"
st_from siloai-stack-poison:latest
out="$(st_build)"; rc=$?
assert_eq       "stack distro: a stack that runs another distro fails the build" "2" "$rc"
assert_contains "stack distro: names the stack and the distro" "$out" "stack poison: the built stack runs fedora (/etc/os-release), but silo.yaml selects distro: debian"
assert_eq       "stack distro: siloai-stack-poison:latest is never published" "absent" \
  "$(jq -r 'if has("siloai-stack-poison:latest") then "present" else "absent" end' "$st_state/images.json")"
assert_eq       "stack distro: the temporary stack tag is removed" "" \
  "$(jq -r 'keys[] | select(startswith("siloai-stack-poison:building-"))' "$st_state/images.json")"
assert_eq       "stack distro: the project image is not built" "0" "$(grep -c "^$st_tag:building-.* siloai-stack-poison" "$st_state/froms")"
printf 'ARG SILO_DISTRO=debian\nFROM siloai-${SILO_DISTRO}:latest\n' > "$st_repo/gone.Containerfile"
jq 'del(."siloai-debian:latest")' "$st_state/images.json" > "$st_state/i" && mv "$st_state/i" "$st_state/images.json"
st_from siloai-stack-gone:latest
out="$(st_build)"; rc=$?
assert_eq       "missing parent: exit 2" "2" "$rc"
assert_contains "missing parent: build hint" "$out" "base image siloai-debian:latest is not built (build it with siloai/build.sh --distro debian)"
printf 'FROM siloai-org-acme-debian:latest\n' > "$st_repo/orgstack.Containerfile"
st_from siloai-stack-orgstack:latest
out="$(st_build --context-only)"; rc=$?
assert_eq       "org root: exit 0" "0" "$rc"
assert_absent   "org root: no private pi inputs read through a stack" "$out" ".config/pi"
assert_eq       "org root: pi helper still in the context" "1" "$(jq -r '.files | has("bin/silo-install-pi") | if . then 1 else 0 end' "$st_proj/.silo/build/build-info.json")"
st_from siloai-stack-NotValid:latest
out="$(st_build --context-only)"; rc=$?
assert_eq       "name: an image outside the stack pattern is built as written" "0" "$rc"
assert_absent   "name: no stack resolved" "$out" "stack:"

# --- pi baseline helper and template ---------------------------------------------------------------------
assert          "pi helper: copied into the context unchanged" cmp -s "$REPO/lib/silo-install-pi.sh" "$st_proj/.silo/build/bin/silo-install-pi"
assert          "pi helper: executable in the context" test -x "$st_proj/.silo/build/bin/silo-install-pi"
assert          "pi helper: bash syntax" bash -n "$REPO/lib/silo-install-pi.sh"
assert          "pi helper: no-op without pi settings" bash -c '[ ! -e /opt/silo-pi ] || exit 0; bash "$1"' _ "$REPO/lib/silo-install-pi.sh"
st_tpl="$REPO/templates/project/Containerfile"
assert          "template: one-line pi step" grep -qx 'RUN silo-install-pi' "$st_tpl"
assert_absent   "template: no inline setup-private-pi block" "$(cat "$st_tpl")" "setup-private-pi --install"
assert_eq       "template: BuildKit form (images only through FROM, no COPY --from)" "" "$(grep -v '^#' "$st_tpl" | grep -n 'COPY --from')"
assert_eq       "template: one FROM, through the BASE_IMAGE arg" 'FROM ${BASE_IMAGE}' "$(grep '^FROM' "$st_tpl")"

# --- mise and shellcheck in the base -----------------------------------------------------------------------
st_mise="$REPO/lib/25-mise.sh"
assert          "mise: bash syntax" bash -n "$st_mise"
assert_eq       "mise: both arches pinned by sha256" "2" "$(grep -cE '^  (x86_64|aarch64)\) +arch=(x64|arm64); +sha=[0-9a-f]{64} ;;$' "$st_mise")"
assert          "mise: fetched through dl_cached (hash-verified)" grep -q 'dl_cached "https://github.com/jdx/mise/releases/download/v$MISE_VERSION/$name" "$tmp/mise.tar.gz" "$sha"' "$st_mise"
assert          "mise: version checked after install" grep -q 'expected mise $MISE_VERSION' "$st_mise"
assert          "mise: installed in the tools stage" grep -q '^RUN --mount=type=cache,target=/opt/dl bash 25-mise.sh$' "$REPO/Containerfile"
assert          "mise: MISE_DATA_DIR and MISE_CONFIG_DIR" \
  bash -c 'tr -d "\\\\\n" < "$1" | grep "ENV MISE_DATA_DIR=/opt/mise *MISE_CONFIG_DIR=/etc/mise" >/dev/null' _ "$REPO/Containerfile"
assert          "mise: shims on the image PATH" grep -q 'PATH=/opt/npm-global/bin:/opt/siloai/bin:/opt/mise/shims:/usr/local/bin' "$REPO/Containerfile"
assert_contains "mise: shims on the project launch PATH" \
  "$(bash -c '. "$1"; printf %s "$SILOAI_CONTAINER_PATH"' _ "$REPO/lib/common.sh")" ":/opt/mise/shims:/usr/local/bin:"
for st_d in debian fedora tumbleweed; do
  st_pkg=shellcheck; [ "$st_d" = debian ] || st_pkg=ShellCheck
  assert "shellcheck: in the $st_d package list" \
    bash -c 'awk -v d="  $2)" '\''$0 == d {on=1; next} on && /^    ;;/ {exit} on'\'' "$1" | grep -w "$3" >/dev/null' _ "$REPO/lib/10-os.sh" "$st_d" "$st_pkg"
done
assert          "shellcheck: checked at the end of the os step" grep -q 'shellcheck --version >/dev/null' "$REPO/lib/10-os.sh"

# WHY: stacks.d/ in this repository ships in every pack, so each file builds only FROM a public base or stack.
st_shipped=("$REPO"/stacks.d/*.Containerfile)
assert          "shipped: at least one public stack" test -f "${st_shipped[0]}"
for f in "${st_shipped[@]}"; do
  assert_eq     "shipped: ${f##*/} builds only FROM public images" "" \
    "$(grep -E '^FROM ' "$f" | grep -vE '^FROM (siloai-(debian|fedora|tumbleweed)|siloai-stack-[a-z0-9][a-z0-9_.-]*):latest( AS [A-Za-z0-9_.-]+)?$')"
done
st_from siloai-stack-chromium:latest
out="$(cd "$st_proj" && env -u XDG_CONFIG_HOME HOME="$st_host" SILOAI_STACKS_DIR="$REPO/stacks.d" FAKE_RT_STATE="$st_state" \
  SILOAI_PODMAN_REMOTE=0 "$REPO/dist/silo-core" project_image --start . --runtime "$st_state/bin/podman" --context-only 2>&1)"
assert_contains "shipped: chromium resolves on the public debian base" "$out" \
  "stack: siloai-stack-chromium:latest $REPO/stacks.d/chromium.Containerfile"

if [ "$st_standalone" = 1 ]; then
  t_summary
fi
