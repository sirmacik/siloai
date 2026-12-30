#!/usr/bin/env bash

il_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  il_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

il_root="$(mktemp -d)"
# shellcheck disable=SC2031 # WHY: each phase owns its cleanup list, including when t_job runs it in a subshell.
T_TMP+=("$il_root")
il_root="$(cd "$il_root" && pwd -P)"
il_home="$il_root/home"
il_reg="$il_home/.config/siloai/projects"
il_bin="$il_root/bin"
mkdir -p "$il_home/ws/alpha" "$il_home/ws/beta" "$il_reg/alpha" "$il_reg/beta" "$il_reg/broken" "$il_home/.config/silo/stacks.d" "$il_bin"
chmod 700 "$il_home" "$il_home/.config" "$il_home/.config/siloai" "$il_reg" "$il_reg"/*
printf 'version: 1\nworkspace_path: ~/ws/alpha\ndistro: fedora\n' > "$il_reg/alpha/silo.yaml"
printf 'FROM siloai-fedora:latest\n' > "$il_reg/alpha/Containerfile"
printf 'version: 1\nworkspace_path: ~/ws/beta\nimage: example/beta:1\n' > "$il_reg/beta/silo.yaml"
printf 'version: 1\nworkspace_path: ~/ws/missing\n' > "$il_reg/broken/silo.yaml"
chmod 600 "$il_reg"/*/silo.yaml
printf 'FROM siloai-debian:latest\n' > "$il_home/.config/silo/stacks.d/web.Containerfile"

cat > "$il_bin/podman" <<'RT'
#!/usr/bin/env bash
while [[ "$1" == --* ]]; do shift; done
[ "$1" = version ] && exit 0
if [ "$1 $2" = "image inspect" ]; then
  case "${!#}" in
    example/beta:1) echo '<no value>'; exit 0 ;;
    siloai-stack-web:latest) echo debian; exit 0 ;;
  esac
  exit 1
fi
exit 1
RT
chmod +x "$il_bin/podman"

il_env() {
  env -u SILOAI_DATA_PROFILE -u SILOAI_STACKS_DIR -u XDG_CONFIG_HOME -u XDG_STATE_HOME -u CONTAINER_HOST \
    HOME="$il_home" SILOAI_RUNTIME="$il_bin/podman" "$@"
}

out="$(il_env "$REPO/silo" images 2>&1)"; rc=$?
assert_eq       "silo images: exit 0 with an invalid entry" "0" "$rc"
assert_contains "silo images: projects section" "$out" "Registered projects"
assert_contains "silo images: stacks section" "$out" "Stacks"
assert_contains "silo images: FROM-ready tag" "$out" "silo-alpha-"
assert_contains "silo images: explicit image shown" "$out" "example/beta:1"
assert_contains "silo images: invalid entry reported inline" "$out" "! broken:"
assert_contains "silo images: stack tag" "$out" "siloai-stack-web:latest"

json="$(il_env "$REPO/silo" images --json 2>&1)"; rc=$?
assert_eq "silo images --json: exit 0" "0" "$rc"
assert_eq "json: project names sorted" "alpha,beta,broken" "$(jq -r '[.projects[].name] | join(",")' <<<"$json")"
assert_eq "json: alpha not built" "not-built" "$(jq -r '.projects[0].built' <<<"$json")"
assert_eq "json: alpha distro" "fedora" "$(jq -r '.projects[0].distro' <<<"$json")"
assert_eq "json: alpha workspace_path" "$il_home/ws/alpha" "$(jq -r '.projects[0].workspace_path' <<<"$json")"
assert_eq "json: alpha tag matches silo-<name>-<tree-id>:latest" "1" "$(jq -r '.projects[0].image | test("^silo-alpha-[0-9a-f]{64}:latest$") | if . then 1 else 0 end' <<<"$json")"
assert_eq "json: beta built" "built" "$(jq -r '.projects[1].built' <<<"$json")"
assert_eq "json: broken status" "error" "$(jq -r '.projects[2].status' <<<"$json")"
assert_contains "json: broken names the missing workspace" "$(jq -r '.projects[2].error' <<<"$json")" "does not exist"
assert_eq "json: web stack built with distro label" "built debian" "$(jq -r '.stacks[] | select(.name == "web") | .built + " " + .distro' <<<"$json")"
assert_eq "json: runtime available" "true" "$(jq -r '.runtime.available' <<<"$json")"
assert_eq "json: deterministic" "$json" "$(il_env "$REPO/silo" images --json 2>&1)"

json="$(il_env SILOAI_RUNTIME="$il_root/absent" "$REPO/silo" images --json 2>&1)"; rc=$?
assert_eq "no runtime: exit 0" "0" "$rc"
assert_eq "no runtime: built is unknown" "unknown unknown" "$(jq -r '[.projects[0].built, .stacks[0].built] | join(" ")' <<<"$json")"
assert_eq "no runtime: runtime unavailable" "false" "$(jq -r '.runtime.available' <<<"$json")"

printf '[defaults]\ncontainer_runtime = "container"\n' > "$il_root/config.toml"
json="$(il_env SILOAI_RUNTIME= SILOAI_CONFIG="$il_root/config.toml" "$REPO/silo" images --json 2>&1)"; rc=$?
assert_eq "configured unsupported runtime: exit 0" "0" "$rc"
assert_eq "configured unsupported runtime: reported unavailable" "container false" "$(jq -r '[.runtime.name, .runtime.available | tostring] | join(" ")' <<<"$json")"
assert_eq "json: error entry distro is -" "-" "$(jq -r '.projects[2].distro' <<<"$(il_env "$REPO/silo" images --json 2>&1)")"

out="$(il_env "$REPO/silo" images --help 2>&1)"; rc=$?
assert_eq       "silo images --help: exit 0" "0" "$rc"
assert_contains "silo images --help: usage" "$out" "usage: silo-core images"
out="$(il_env "$REPO/silo" images extra 2>&1)"; rc=$?
assert_eq       "silo images extra: refused" "1" "$([ "$rc" != 0 ] && echo 1 || echo 0)"
assert_contains "silo help documents images" "$(il_env "$REPO/silo" --help)" "silo images [--json]"
assert          "silo images: registry untouched" test ! -e "$il_reg/alpha/build"

[ "$il_standalone" = 0 ] || t_summary
