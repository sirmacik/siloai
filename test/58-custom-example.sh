#!/usr/bin/env bash

ce_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  ce_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

ce_dir="$REPO/examples/siloai-custom-example"
ce_root="$(mktemp -d)"; T_TMP+=("$ce_root")
ce_rt="$ce_root/podman"
cat > "$ce_rt" <<FAKE
#!/usr/bin/env bash
S="$ce_root"
printf '%s\n' "\$*" >> "\$S/calls"
os_of() { case "\$1" in tumbleweed) echo opensuse-tumbleweed ;; *) echo "\$1" ;; esac; }
stage_id() {
  if [ -n "\${CE_MOVE_ALL:-}" ] && [ -e "\$S/built" ]; then echo "id-newer-\${1//[:\/]/-}"; else echo "id-\${1//[:\/]/-}"; fi
}
case "\$1" in
  image)
    case "\$2" in
      exists) exit 1 ;;
      inspect)
        if [ "\$3" = --format ]; then fmt="\$4" ref="\$5"; else fmt="" ref="\$3"; fi
        if [ -z "\$fmt" ]; then [ -z "\${CE_NO_BASE:-}" ] || exit 125; exit 0; fi
        case "\$fmt" in
          '{{.Id}}') if [ -n "\${CE_MOVE_DURING_BUILD:-}" ] && [ -e "\$S/built" ]; then echo id-newer; else stage_id "\$ref"; fi ;;
          *io.siloai.distro*) echo "\${CE_LABEL:-\$(cat "\$S/distro")}" ;;
          *io.siloai.agent.*) echo 1.0.0 ;;
          *io.siloai.stage.*)
            d="\${ref#siloai-}"; d="\${d%:latest}"
            st="\$(sed -E 's/.*io\.siloai\.stage\.([a-z-]+).*/\1/' <<<"\$fmt")"
            case "\$st" in
              tools) r="siloai-\$d-tools:latest" ;;
              agent-build) r="siloai-agent-build:latest" ;;
              *) r="siloai-\$st:1.0.0" ;;
            esac
            if [ "\$st" = "\${CE_STALE_STAGE:-}" ]; then echo id-older; else stage_id "\$r"; fi ;;
        esac ;;
    esac ;;
  build) for a in "\$@"; do case "\$a" in DISTRO=*) echo "\${a#DISTRO=}" > "\$S/distro" ;; esac; done
         : > "\$S/built"; exit "\${CE_BUILD_RC:-0}" ;;
  run) echo "ID=\${CE_OSID:-\$(os_of "\$(cat "\$S/distro")")}" ;;
esac
exit 0
FAKE
chmod +x "$ce_rt"
ce_build() {
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  : > "$ce_root/calls"; : > "$ce_root/distro"; rm -f "$ce_root/built"
  env -u SILOAI_BASE_REPO -u SILOAI_AGENT_COOLDOWN_DAYS -u SILOAI_STABLE_TIMESTAMP -u SILOAI_DEBUG \
    ${envs[@]+"${envs[@]}"} SILOAI_RUNTIME="$ce_rt" SILOAI_BUILD_EPOCH=1795132800 \
    bash "$ce_dir/build.sh" "$@" >"$ce_root/out" 2>&1
}
ce_calls() { cat "$ce_root/calls"; }
ce_line() { grep -n -m1 -E "$1" "$ce_root/calls" | cut -d: -f1; }

for d in debian fedora tumbleweed; do
  os="$(siloai_distro_os_id "$d")"
  ce_build -- --distro "$d" --agent-version pi=1.10.0; rc=$?
  calls="$(ce_calls)"
  assert_eq       "example $d: build exits 0" "0" "$rc"
  assert_contains "example $d: DISTRO build argument" "$calls" "--build-arg DISTRO=$d -f $ce_dir/Containerfile.custom"
  assert_contains "example $d: core stage image from the base label" "$calls" "--build-arg CLAUDE_IMAGE=siloai-agent-claude:1.0.0 --build-arg CLAUDE_VERSION=1.0.0"
  assert_contains "example $d: agy stage image" "$calls" "--build-arg AGY_IMAGE=siloai-agent-agy:1.0.0"
  assert_contains "example $d: pinned example agent" "$calls" "--build-arg PI_VERSION=1.10.0"
  assert_contains "example $d: stage label of the tools stage" "$calls" "--label io.siloai.stage.tools=id-siloai-$d-tools-latest"
  assert_contains "example $d: stage label of the agent builder" "$calls" "--label io.siloai.stage.agent-build=id-siloai-agent-build-latest"
  assert_contains "example $d: stage label of an agent stage" "$calls" "--label io.siloai.stage.agent-codex=id-siloai-agent-codex-1.0.0"
  assert_contains "example $d: podman never pulls a FROM image" "$calls" "build --pull=never --platform"
  assert_contains "example $d: stable timestamp" "$calls" "--timestamp=1795132800"
  assert_contains "example $d: builds under a temporary tag" "$calls" "-t siloai-custom-$d:latest-building-"
  assert_absent   "example $d: never builds straight into the published tag" "$calls" "-t siloai-custom-$d:latest $ce_dir"
  assert_contains "example $d: reads the built distro label" "$calls" "io.siloai.distro\"}} siloai-custom-$d:latest-building-"
  assert_contains "example $d: reads the os-release ID ($os)" "$calls" "run --rm --network=none --entrypoint cat siloai-custom-$d:latest-building-"
  b="$(ce_line '^build ')"; r="$(ce_line '^run ')"; t="$(ce_line "^tag siloai-custom-$d:latest-building-[0-9-]+ siloai-custom-$d:latest\$")"
  if [ -n "$b" ] && [ -n "$r" ] && [ -n "$t" ] && [ "$b" -lt "$r" ] && [ "$r" -lt "$t" ]; then
    ok "example $d: the published tag moves after the build and the checks"
  else fail "example $d: the published tag moves after the build and the checks" "build=$b run=$r tag=$t"; fi
  assert_contains "example $d: temporary tag removed without pruning" "$calls" "rmi --no-prune siloai-custom-$d:latest-building-"
  assert_eq       "example $d: only its own published tag moves" "1" "$(grep -c '^tag ' "$ce_root/calls")"

  ce_build CE_LABEL=other -- --distro "$d" --agent-version pi=1.10.0; rc=$?
  assert_eq       "example $d: wrong distro label fails" "1" "$rc"
  assert_absent   "example $d: wrong distro label moves no tag" "$(ce_calls)" "tag siloai-custom-"
  assert_contains "example $d: refused image removed" "$(ce_calls)" "rmi --no-prune siloai-custom-$d:latest-building-"
  ce_build CE_OSID=alpine -- --distro "$d" --agent-version pi=1.10.0; rc=$?
  assert_eq       "example $d: wrong os-release ID fails" "1" "$rc"
  assert_absent   "example $d: wrong os-release ID moves no tag" "$(ce_calls)" "tag siloai-custom-"
  ce_build CE_BUILD_RC=1 -- --distro "$d" --agent-version pi=1.10.0; rc=$?
  assert_eq       "example $d: failed build fails" "1" "$rc"
  assert_absent   "example $d: failed build moves no tag" "$(ce_calls)" "tag siloai-custom-"
  assert_contains "example $d: failed build's temporary tag removed" "$(ce_calls)" "rmi --no-prune siloai-custom-$d:latest-building-"
  ce_build CE_MOVE_DURING_BUILD=1 -- --distro "$d" --agent-version pi=1.10.0; rc=$?
  assert_eq       "example $d: stage tag moved during the build fails" "1" "$rc"
  assert_absent   "example $d: stage tag moved during the build moves no tag" "$(ce_calls)" "tag siloai-custom-"
  ce_build CE_MOVE_ALL=1 -- --distro "$d" --agent-version pi=1.10.0; rc=$?
  assert_eq       "example $d: base and stage tags moved together during the build fails" "1" "$rc"
  assert_absent   "example $d: base and stage tags moved together moves no tag" "$(ce_calls)" "tag siloai-custom-"
  assert_contains "example $d: names the moved stage tag" "$(cat "$ce_root/out")" "stage tag siloai-$d-tools:latest moved during the build"
done

ce_build -- --build-arg PI_VERSION=2.0.0; rc=$?
assert_eq       "example: PI_VERSION build argument accepted" "0" "$rc"
assert_contains "example: PI_VERSION becomes the checked agent version" "$(ce_calls)" "--build-arg PI_VERSION=2.0.0"
assert_eq       "example: PI_VERSION passed once" "1" "$(grep -o 'PI_VERSION=' "$ce_root/calls" | wc -l | tr -d ' ')"

ce_refused() {
  local label="$1" want="$2" msg="$3"; shift 3
  ce_build "$@"; local rc=$?
  assert_eq       "example: $label refused (exit $want)" "$want" "$rc"
  assert_contains "example: $label message" "$(cat "$ce_root/out")" "$msg"
  assert_absent   "example: $label builds nothing" "$(ce_calls)" "build "
}
ce_refused "unknown distro"          1 "unknown distro 'arch'"            -- --distro arch --agent-version pi=1.10.0
assert_eq  "example: unknown distro calls no runtime" "" "$(ce_calls)"
ce_refused "DISTRO build argument"   2 "pass the distro with --distro"    -- --distro debian --build-arg DISTRO=fedora
ce_refused "DISTRO=… build argument" 2 "pass the distro with --distro"    -- --build-arg=DISTRO=fedora
ce_refused "core image override"     2 "follow the base image"            -- --build-arg CLAUDE_IMAGE=evil:1
ce_refused "core version override"   2 "follow the base image"            -- --build-arg CODEX_VERSION=9.9.9
ce_refused "core agent pin"          2 "is not an agent of this layer"    -- --agent-version claude=1.0.0
ce_refused "malformed version"       2 "expected <agent>=<version>"       -- --agent-version 'pi=1;rm'
ce_refused "PI_VERSION without value" 2 "expected PI_VERSION=<version>"   -- --build-arg PI_VERSION
ce_refused "output tag"              2 "is not accepted"                  -- --distro fedora -t siloai-custom-debian:latest
ce_refused "short flag cluster"      2 "is not accepted"                  -- -qt x
ce_refused "target"                  2 "builds every stage itself"        -- --target custom-tools
ce_refused "build-arg file"          2 "pass each value"                  -- --build-arg-file args.conf
ce_refused "second Containerfile"    2 "-f is not accepted"               -- -f other.Containerfile
ce_refused "attached Containerfile"   2 "-fother.Containerfile is not accepted" -- -fother.Containerfile
ce_refused "Containerfile in a cluster" 2 "-qf is not accepted"            -- -qf other.Containerfile
ce_refused "long --file"             2 "--file=other is not accepted"     -- --file=other
ce_refused "podman --from"           2 "--from is not accepted"           -- --from evil:latest
ce_refused "podman --from="          2 "--from=evil:latest is not accepted" -- --from=evil:latest
ce_refused "build context override"  2 "--build-context=x=y is not accepted" -- --build-context=x=y
ce_refused "pull policy"             2 "--pull=always is not accepted"    -- --pull=always
ce_refused "malformed PI_VERSION"    2 "expected <agent>=<version>"       -- --build-arg 'PI_VERSION=$(id)'
ce_refused "stale agent builder tag" 1 "stage tag siloai-agent-build:latest holds" CE_STALE_STAGE=agent-build -- --agent-version pi=1.10.0
ce_refused "missing base"            1 "base siloai-tumbleweed:latest is missing" CE_NO_BASE=1 -- --distro tumbleweed --agent-version pi=1.10.0
ce_refused "stale stage tag"         1 "stage tag siloai-fedora-tools:latest holds" CE_STALE_STAGE=tools -- --distro fedora --agent-version pi=1.10.0
ce_refused "stale agent stage tag"   1 "stage tag siloai-agent-codex:1.0.0 holds" CE_STALE_STAGE=agent-codex -- --agent-version pi=1.10.0

ce_fork="$ce_root/fork"; ce_super="$ce_fork/siloai/src/siloai"; mkdir -p "$ce_super/lib"
cp -R "$ce_dir" "$ce_fork/my-layer"
for f in "$REPO"/lib/*; do ln -s "$f" "$ce_super/lib/${f##*/}"; done
ln -s "$REPO/wrappers" "$ce_super/wrappers"
rm "$ce_super/lib/resolve-agent-versions.sh"
printf '#!/usr/bin/env bash\nfor a in "$@"; do echo "$a=${CE_RESOLVED:-3.1.4}"; done\n' > "$ce_super/lib/resolve-agent-versions.sh"
chmod +x "$ce_super/lib/resolve-agent-versions.sh"
ce_dir_real="$ce_dir"; ce_dir="$ce_fork/my-layer"
ce_build -- --distro fedora; rc=$?
assert_eq       "example fork: builds beside a superproject (../siloai/src/siloai, the README layout)" "0" "$rc"
env -u SILOAI_BASE_REPO HOME="$ce_root/home" bash "$ce_dir/wrappers/install.sh" --prefix "$ce_root/fork-bin" >"$ce_root/out" 2>&1; rc=$?
assert_eq       "example fork: wrapper finds the base beside a superproject" "0" "$rc"
assert_contains "example fork: wrapper alias selects the custom layer" "$(cat "$ce_root/fork-bin/sc" 2>/dev/null)" "SILOAI_LAYER=custom"
assert_contains "example fork: unpinned agent from the resolver" "$(ce_calls)" "--build-arg PI_VERSION=3.1.4"
ce_build CE_RESOLVED='1;x' -- --distro fedora; rc=$?
assert_eq       "example fork: invalid resolved version refused" "1" "$rc"
assert_absent   "example fork: invalid resolved version builds nothing" "$(ce_calls)" "build "
mv "$ce_super" "$ce_fork/clone" && rm -rf "$ce_fork/siloai" && mv "$ce_fork/clone" "$ce_fork/siloai"
ce_build -- --distro fedora --agent-version pi=1.10.0; rc=$?
assert_eq       "example fork: builds beside a base clone (../siloai)" "0" "$rc"
env -u SILOAI_BASE_REPO HOME="$ce_root/home" bash "$ce_dir/wrappers/install.sh" --prefix "$ce_root/clone-bin" >"$ce_root/out" 2>&1; rc=$?
assert_eq       "example fork: wrapper finds a base clone" "0" "$rc"
mv "$ce_fork/siloai" "$ce_fork/base"
env -u SILOAI_BASE_REPO HOME="$ce_root/home" bash "$ce_dir/wrappers/install.sh" --prefix "$ce_root/none-bin" >"$ce_root/out" 2>&1; rc=$?
assert_eq       "example fork: wrapper without a base fails" "1" "$rc"
assert_contains "example fork: wrapper names SILOAI_BASE_REPO" "$(cat "$ce_root/out")" "set SILOAI_BASE_REPO"
ce_build -- --distro fedora --agent-version pi=1.10.0; rc=$?
assert_eq       "example fork: no base checkout found" "1" "$rc"
assert_contains "example fork: names SILOAI_BASE_REPO" "$(cat "$ce_root/out")" "set SILOAI_BASE_REPO"
ce_build SILOAI_BASE_REPO="$ce_fork/base" -- --distro fedora --agent-version pi=1.10.0; rc=$?
assert_eq       "example fork: SILOAI_BASE_REPO selects the base" "0" "$rc"
ce_dir="$ce_dir_real"

cf="$(cat "$ce_dir/Containerfile.custom")"
assert_contains "example: Containerfile builds FROM the base tools stage" "$cf" 'FROM siloai-${DISTRO}-tools:latest AS custom-tools'
assert_contains "example: Containerfile labels the distro" "$cf" 'LABEL io.siloai.distro="${DISTRO}"'
assert_contains "example: agent stage on the base's npm builder" "$cf" 'FROM siloai-agent-build:latest AS agent-pi'
for f in build.sh lib/60-example-tools.sh lib/70-example-agent.sh wrappers/install.sh; do
  assert "example: $f passes bash -n" bash -n "$ce_dir/$f"
  assert "example: $f is executable" test -x "$ce_dir/$f"
done
ce_all="$(cat "$ce_dir"/README.md "$ce_dir"/build.sh "$ce_dir"/Containerfile.custom "$ce_dir"/lib/*.sh "$ce_dir"/wrappers/*.sh)"
assert_absent   "example: no working anchors" "$ce_all" "AIDEV-"
assert_absent   "example: no pi model or settings file" "$ce_all" "models.json"
for d in debian fedora tumbleweed; do
  assert_contains "example: tool step covers $d" "$(cat "$ce_dir/lib/60-example-tools.sh")" "  $d)"
done
assert_contains "example: README explains adding a tool" "$(cat "$ce_dir/README.md")" "**Add a tool.**"
assert_contains "example: README explains adding an agent" "$(cat "$ce_dir/README.md")" "**Add an agent.**"
assert_contains "example: README explains adding a wrapper" "$(cat "$ce_dir/README.md")" "**Add a wrapper.**"
assert_contains "example: README selects the layer" "$(cat "$ce_dir/README.md")" 'layer = "custom"'

ce_bin="$ce_root/bin"
env -u SILOAI_BASE_REPO HOME="$ce_root/home" bash "$ce_dir/wrappers/install.sh" --prefix "$ce_bin" >/dev/null 2>&1; rc=$?
assert_eq       "example wrapper: installs" "0" "$rc"
assert_contains "example wrapper: alias selects the custom layer" "$(cat "$ce_bin/sc" 2>/dev/null)" "SILOAI_LAYER=custom"
assert          "example wrapper: silo entrypoint linked" test -L "$ce_bin/silo"

if [ "$ce_standalone" = 1 ]; then
  t_summary
fi
