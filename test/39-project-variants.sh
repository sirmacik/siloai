#!/usr/bin/env bash
# 39-project-variants.sh — silo.yaml home modes and variants (ticket-096): schema, per-agent and
# variant homes, selection via SILOAI_VARIANT / `silo @name`, effective-policy dry run, inherit,
# ephemeral home, harden/network parity with the scoped profile, refusals, sync seeding, live isolation.
# Standalone: bash test/39-project-variants.sh   (also sourced by test.sh quick)

pv_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  pv_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

pv_root="$(mktemp -d)"; T_TMP+=("$pv_root")
pv_root="$(cd "$pv_root" && pwd -P)"
pv_host="$pv_root/host-home"; mkdir -p "$pv_host"

pv_tree() {
  mkdir -p "$1/.silo" "$1/w"
  printf '%s\n' "$2" > "$1/.silo/silo.yaml"
  chmod 600 "$1/.silo/silo.yaml"
}
pv_run() {
  local dir="$1"; shift
  (cd "$dir" && env -u SILOAI_DATA_PROFILE HOME="$pv_host" "$REPO/run.sh" "$@" 2>&1)
}
pv_dry() { local dir="$1"; shift; SILOAI_DRYRUN=1 pv_run "$dir" "$@"; }
pv_py() { "$REPO/dist/silo-core" project_home "$@"; }

# schema
pv_bad() {
  local name="$1" body="$2" want="$3" out rc
  pv_tree "$pv_root/schema" "$body"
  out="$(pv_dry "$pv_root/schema/w" claude)"; rc=$?
  assert_eq "schema: $name exits 2" "2" "$rc"
  assert_contains "schema: $name message" "$out" "$want"
}
pv_base=$'version: 1\nworkspace: cwd'
pv_bad "unknown variant key"   "$pv_base"$'\nvariants:\n  ci: {mounts: [/root]}' "unknown variants.ci key(s): mounts"
pv_bad "podman_args in variant" "$pv_base"$'\nvariants:\n  ci: {podman_args: "--privileged"}' "unknown variants.ci key(s): podman_args"
pv_bad "variant named default" "$pv_base"$'\nvariants:\n  default: {}' "must not be 'default'"
pv_bad "variant named agent-*" "$pv_base"$'\nvariants:\n  agent-x: {}' "must not start with 'agent-'"
pv_bad "uppercase variant"     "$pv_base"$'\nvariants:\n  CI: {}' "must match"
pv_bad "variant not a mapping" "$pv_base"$'\nvariants:\n  ci: isolated' "variants.ci must be a mapping"
pv_bad "bad variant home"      "$pv_base"$'\nvariants:\n  ci: {home: host}' "variants.ci.home must be one of shared, per-agent, isolated, none"
pv_bad "bad variant image"     "$pv_base"$'\nvariants:\n  ci: {image: "--privileged"}' "variants.ci.image must be a container image reference"
pv_bad "harden not a bool"     "$pv_base"$'\nvariants:\n  ci: {harden: "yes"}' "variants.ci.harden must be true or false"
pv_bad "network none unhardened" "$pv_base"$'\nvariants:\n  ci: {network: none}' "variants.ci: constrained networking requires runtime hardening"
pv_bad "gateway unhardened"    "$pv_base"$'\nvariants:\n  ci: {network: gateway}' "constrained networking requires runtime hardening"
pv_bad "bad network"           "$pv_base"$'\nvariants:\n  ci: {network: host, harden: true}' "unsupported data network mode"
pv_bad "snapshot with none"    "$pv_base"$'\nvariants:\n  ci: {home: none, snapshot: true}' "needs a persistent home"
pv_bad "no snapshot for shared" "$pv_base"$'\nvariants:\n  ci: {home: shared, snapshot: false}' "silo home sync always seeds the shared home"
pv_bad "shared widens per-agent" "$pv_base"$'\nhome_mode: per-agent\nvariants:\n  ci: {home: shared}' "would widen home_mode: per-agent"
pv_bad "per-agent opt-out under per-agent default" "$pv_base"$'\nhome_mode: per-agent\nvariants:\n  lean: {home: per-agent, snapshot: false}' "disagree on snapshot ((project default)=true, lean=false)"
pv_bad "per-agent variants disagree on snapshot" "$pv_base"$'\nvariants:\n  a: {home: per-agent}\n  b: {home: per-agent, snapshot: false}' "disagree on snapshot (a=true, b=false)"
pv_bad "unknown default_variant" "$pv_base"$'\nvariants:\n  ci: {}\ndefault_variant: dev' "default_variant must name a variant"
pv_bad "inherit not a bool"    "$pv_base"$'\ninherit: "no"' "inherit must be true or false"
pv_bad "duplicate variant"     "$pv_base"$'\nvariants:\n  ci: {}\n  ci: {}' "duplicate key"
pv_tree "$pv_root/schema" "$pv_base"$'\nhome_mode: per-agent\ninherit: false\ndefault_variant: ci\nvariants:\n  ci: {image: example/ci:1, home: isolated, harden: true, network: none, snapshot: false}\n  tmp: {home: none}\n  dev: {}'
assert_eq "schema: full variant set accepted" "0" "$(pv_dry "$pv_root/schema/w" claude >/dev/null; echo $?)"

# ticket-140: a variant narrows the host data_env/data_gh grants (role presets); it never adds one
pv_bad "data_gh: true widens"  "$pv_base"$'\nvariants:\n  r: {data_gh: true}' "variants.r.data_gh must be false"
pv_bad "data_env not a list"   "$pv_base"$'\nvariants:\n  r: {data_env: OPENAI_API_KEY}' "variants.r.data_env must be a list"
pv_bad "data_env bad name"     "$pv_base"$'\nvariants:\n  r: {data_env: [openai_key]}' "variants.r.data_env entry 'openai_key' must be an environment variable name"
pv_cfg="$pv_root/grants.toml"
printf '[defaults]\ndata_env = "OPENAI_API_KEY OPENAI_BASE_URL"\ndata_gh = true\n' > "$pv_cfg"; chmod 600 "$pv_cfg"
pv_tree "$pv_root/roles" "$pv_base"$'\nvariants:\n  research: {data_gh: false, data_env: []}\n  build: {data_env: [OPENAI_API_KEY, NOT_GRANTED]}\n  offline: {harden: true, network: none, data_gh: false, data_env: []}'
pv_grants() { SILOAI_CONFIG="$pv_cfg" OPENAI_API_KEY=synthetic-140 OPENAI_BASE_URL=https://example.invalid GH_TOKEN=synthetic-140 pv_dry "$pv_root/roles/w" "$@"; }
out="$(pv_grants claude)"
assert_contains "grants: the project default keeps the host grants" "$out" "grants env=OPENAI_API_KEY OPENAI_BASE_URL gh=true withheld=none"
assert_contains "grants: the project default forwards GH_TOKEN" "$out" "-e GH_TOKEN"
out="$(SILOAI_VARIANT=research pv_grants claude)"; rc=$?
assert_eq       "grants: research launches" "0" "$rc"
assert_contains "grants: research keeps no grant" "$out" "grants env=none gh=false withheld=OPENAI_API_KEY OPENAI_BASE_URL gh"
assert_absent   "grants: research forwards no data_env variable" "$out" "-e OPENAI_"
assert_absent   "grants: research forwards no GH_TOKEN" "$out" "-e GH_TOKEN"
out="$(SILOAI_VARIANT=build pv_grants claude)"
assert_contains "grants: build keeps only the listed granted names" "$out" "grants env=OPENAI_API_KEY gh=true withheld=OPENAI_BASE_URL"
assert_contains "grants: build forwards the kept name" "$out" "-e OPENAI_API_KEY"
assert_absent   "grants: a listed name the host does not grant is not forwarded" "$out" "NOT_GRANTED"
assert_eq       "grants: offline plans zero grants" "[] false" \
  "$(cd "$pv_root/roles/w" && pv_py plan --start . --home "$pv_host" --variant offline --env-names "OPENAI_API_KEY" --gh true 2>/dev/null | jq -rc '"\(.env_names) \(.gh)"')"
# ticket-201: MISTRAL_API_KEY reaches vibe and vibe-acp by name, only when the host grants it and sets it
pv_vcfg="$pv_root/vibe-grants.toml"; printf '[defaults]\ndata_env = "MISTRAL_API_KEY"\n' > "$pv_vcfg"; chmod 600 "$pv_vcfg"
for va in vibe vibe-acp; do
  out="$(SILOAI_CONFIG="$pv_vcfg" MISTRAL_API_KEY=synthetic-vibe-201 pv_dry "$pv_root/roles/w" "$va")"; rc=$?
  assert_eq       "vibe grant: $va launches" "0" "$rc"
  assert_contains "vibe grant: $va gets MISTRAL_API_KEY by name" "$out" "-e MISTRAL_API_KEY"
  assert_absent   "vibe grant: $va never shows the key value" "$out" "synthetic-vibe-201"
  assert_absent   "vibe grant: $va has no -e MISTRAL_API_KEY=" "$out" "MISTRAL_API_KEY="
  out="$(SILOAI_CONFIG="$pv_cfg" MISTRAL_API_KEY=synthetic-vibe-201 pv_dry "$pv_root/roles/w" "$va")"
  assert_absent   "vibe grant: $va without the grant gets no key" "$out" "MISTRAL_API_KEY"
done
out="$(SILOAI_VARIANT=research SILOAI_CONFIG="$pv_vcfg" MISTRAL_API_KEY=synthetic-vibe-201 pv_dry "$pv_root/roles/w" vibe)"
assert_absent   "vibe grant: the research variant withholds the key" "$out" "-e MISTRAL_API_KEY"
pv_cfg_bad="$pv_root/badgrants.toml"; printf '[defaults]\ndata_env = "HOME"\n' > "$pv_cfg_bad"; chmod 600 "$pv_cfg_bad"
out="$(SILOAI_CONFIG="$pv_cfg_bad" SILOAI_VARIANT=research pv_dry "$pv_root/roles/w" claude)"; rc=$?
assert_eq       "grants: a reserved host grant is refused under research too" "2:reserved" "$rc:$(printf '%s' "$out" | grep -o 'reserved' | sed -n '1p')"

# backward compatibility: a file without the new keys behaves as before
pv_tree "$pv_root/compat" "$pv_base"
out="$(pv_dry "$pv_root/compat/w" claude)"
assert_contains "compat: shared .silo-home mounted" "$out" "-v $pv_root/compat/.silo-home:/home/dev "
assert_contains "compat: policy line shows the default" "$out" "variant=default home_mode=shared harden=false network=open snapshot=true inherit=true"
assert_absent   "compat: no .silo-homes" "$out" ".silo-homes"
assert_absent   "compat: no hardening flags" "$out" "--read-only"
assert "compat: dry run creates nothing" test ! -e "$pv_root/compat/.silo-homes"

# per-agent homes
pa="$pv_root/pa"
pv_tree "$pa" "$pv_base"$'\nhome_mode: per-agent'
c_out="$(pv_dry "$pa/w" claude)"; x_out="$(pv_dry "$pa/w" codex)"
assert_contains "per-agent: claude home" "$c_out" "-v $pa/.silo-homes/agent-claude:/home/dev "
assert_contains "per-agent: codex home"  "$x_out" "-v $pa/.silo-homes/agent-codex:/home/dev "
assert_absent   "per-agent: claude never sees codex home" "$c_out" "agent-codex"
assert_absent   "per-agent: shared home not mounted" "$c_out" "/.silo-home:"
assert_contains "per-agent: dry run reports creation" "$c_out" "would create $pa/.silo-homes/agent-claude"
assert_absent   "per-agent: no sync hint without a snapshot section" "$c_out" "silo home sync"
assert "per-agent: dry run creates nothing" test ! -e "$pa/.silo-homes"
assert_contains "per-agent: shell gets its own home" "$(pv_dry "$pa/w" shell)" "-v $pa/.silo-homes/agent-shell:/home/dev "
assert_contains "per-agent: SILOAI_HOME_AGENT borrows an agent home" \
  "$(SILOAI_HOME_AGENT=cx pv_dry "$pa/w" shell)" "-v $pa/.silo-homes/agent-codex:/home/dev "
assert_contains "per-agent: SILOAI_HOME_AGENT refused for an agent" \
  "$(SILOAI_HOME_AGENT=codex pv_dry "$pa/w" claude)" "applies to shell and plain commands"
assert_contains "per-agent: SILOAI_HOME_AGENT must be an agent" \
  "$(SILOAI_HOME_AGENT=../x pv_dry "$pa/w" shell)" "SILOAI_HOME_AGENT must name an agent"
pv_py prepare --tree "$pa" --project-home "$pa/.silo-homes/agent-claude" >/dev/null 2>&1
pv_py prepare --tree "$pa" --project-home "$pa/.silo-homes/agent-codex" >/dev/null 2>&1
assert_eq "per-agent: .silo-homes is 0700" "700" "$(stat -c %a "$pa/.silo-homes" 2>/dev/null)"
assert_eq "per-agent: agent home is 0700" "700" "$(stat -c %a "$pa/.silo-homes/agent-claude" 2>/dev/null)"
assert "per-agent: shared default home untouched" test ! -e "$pa/.silo-home"
assert "per-agent: codex store set in the codex home" grep -q 'cli_auth_credentials_store' "$pa/.silo-homes/agent-codex/.codex/config.toml"
assert_contains "prepare: home outside .silo-homes refused" \
  "$(pv_py prepare --tree "$pa" --project-home "$pv_root/elsewhere" 2>&1)" "is not $pa/.silo-home or a home directly inside"
chmod 770 "$pa/.silo-homes"
assert_contains "prepare: group-writable .silo-homes refused" \
  "$(pv_py prepare --tree "$pa" --project-home "$pa/.silo-homes/agent-claude" 2>&1)" "not writable by group/others"
chmod 700 "$pa/.silo-homes"
mkdir -p "$pa/.silo/" && printf '{"version":1,"settings":{"packages":["npm:demo@1"]}}\n' > "$pa/.silo/pi-seed.json"
pv_py prepare --tree "$pa" --project-home "$pa/.silo-homes/agent-pi" >/dev/null 2>&1
assert "pi seed: merged into the per-agent home" grep -q 'npm:demo@1' "$pa/.silo-homes/agent-pi/.pi/agent/settings.json"
assert "pi seed: state recorded per home inside .silo" test -f "$pa/.silo/pi-seed-applied/agent-pi"
assert "pi seed: shared-home state untouched" test ! -e "$pa/.silo/pi-seed.applied"

# isolated variant under a per-agent default keeps agents apart
pi_="$pv_root/pi"
pv_tree "$pi_" "$pv_base"$'\nhome_mode: per-agent\nvariants:\n  ci: {home: isolated}'
c_out="$(SILOAI_VARIANT=ci pv_dry "$pi_/w" claude)"; x_out="$(SILOAI_VARIANT=ci pv_dry "$pi_/w" codex)"
assert_contains "isolated+per-agent: claude home" "$c_out" "-v $pi_/.silo-homes/ci.agent-claude:/home/dev "
assert_contains "isolated+per-agent: codex home"  "$x_out" "-v $pi_/.silo-homes/ci.agent-codex:/home/dev "
assert_absent   "isolated+per-agent: claude never mounts codex's" "$c_out" "agent-codex"
assert_absent   "isolated+per-agent: no shared variant home" "$c_out" "/.silo-homes/ci:"
assert_absent   "isolated+per-agent: not the default agent home" "$c_out" "/.silo-homes/agent-claude:"

# nested trees inside another tree's managed directories
ne="$pv_root/nest"; mkdir -p "$ne/.silo-home" "$ne/.silo-homes/agent-claude"; chmod 700 "$ne/.silo-home" "$ne/.silo-homes" "$ne/.silo-homes/agent-claude"
pv_tree "$ne" "$pv_base"
for managed in .silo-home .silo-homes/agent-claude .silo; do
  pv_tree "$ne/$managed/inner" "$pv_base"
  out="$(pv_dry "$ne/$managed/inner/w" claude)"; rc=$?
  assert_eq       "nest: tree inside $managed exits 2" "2" "$rc"
  assert_contains "nest: tree inside $managed refused" "$out" "is inside $ne/${managed%%/*}"
  assert          "nest: no home created inside $managed" test ! -e "$ne/$managed/inner/.silo-home"
  assert_contains "nest: sync refused inside $managed" \
    "$(cd "$ne/$managed/inner/w" && HOME="$pv_host" "$REPO/silo" home sync 2>&1)" "is inside $ne/${managed%%/*}"
done
assert_contains "nest: prepare refused too" \
  "$(pv_py prepare --tree "$ne/.silo-home/inner" 2>&1)" "a tree's homes must not nest inside another home"
mkdir -p "$pv_root/anc2/.silo-home/proj"; chmod 700 "$pv_root/anc2/.silo-home"
pv_tree "$pv_root/anc2/.silo-home/proj" "$pv_base"
assert_contains "nest: tree inside a bare ancestor overlay home refused" \
  "$(pv_dry "$pv_root/anc2/.silo-home/proj/w" claude)" "is inside $pv_root/anc2/.silo-home"
# a tree whose root itself is a managed directory (ticket-103)
nr="$pv_root/nestroot"; mkdir -p "$nr/.silo-home" "$nr/.silo-homes/agent-claude"
chmod 700 "$nr/.silo-home" "$nr/.silo-homes" "$nr/.silo-homes/agent-claude"
pv_tree "$nr" "$pv_base"
for managed in .silo-home .silo-homes .silo-homes/agent-claude .silo; do
  pv_tree "$nr/$managed" "$pv_base"
  out="$(pv_dry "$nr/$managed/w" claude)"; rc=$?
  assert_eq       "nest-root: tree at $managed exits 2" "2" "$rc"
  assert_contains "nest-root: tree at $managed refused by plan" "$out" "must not nest inside another home or .silo"
  assert          "nest-root: no home created at $managed" test ! -e "$nr/$managed/.silo-home"
  out="$(pv_py prepare --tree "$nr/$managed" 2>&1)"; rc=$?
  assert_eq       "nest-root: prepare at $managed exits 2" "2" "$rc"
  assert_contains "nest-root: prepare at $managed refused" "$out" "must not nest inside another home or .silo"
  assert          "nest-root: prepare created nothing at $managed" test ! -e "$nr/$managed/.silo-home"
  assert_contains "nest-root: sync at $managed refused" \
    "$(cd "$nr/$managed/w" && HOME="$pv_host" "$REPO/silo" home sync 2>&1)" "must not nest inside another home or .silo"
  assert_contains "nest-root: init --containerfile at $managed refused" \
    "$(cd "$nr/$managed/w" && HOME="$pv_host" "$REPO/silo" init --containerfile 2>&1)" "must not nest inside another home or .silo"
  assert          "nest-root: no Containerfile written at $managed" test ! -e "$nr/$managed/.silo/Containerfile"
done
ni="$pv_root/nestinit"; mkdir -p "$ni/.silo-home" "$ni/.silo-homes/agent-claude/sub" "$ni/.silo/sub"
chmod 700 "$ni/.silo-home" "$ni/.silo-homes" "$ni/.silo-homes/agent-claude"
for managed in .silo-home .silo-homes .silo-homes/agent-claude .silo-homes/agent-claude/sub .silo .silo/sub; do
  before="$(find "$ni" | sort)"
  out="$(cd "$pv_root" && HOME="$pv_host" "$REPO/silo" init "$ni/$managed" 2>&1)"; rc=$?
  assert_eq       "nest-init: init at $managed exits 2" "2" "$rc"
  assert_contains "nest-init: init at $managed refused" "$out" "must not nest inside another home or .silo"
  assert_eq       "nest-init: init at $managed creates nothing" "$before" "$(find "$ni" | sort)"
done

# generated home directory names: one 63-character limit at plan and prepare time (ticket-103)
nl="$pv_root/namelen"
pv_tree "$nl" "$pv_base"$'\nhome_mode: per-agent\nvariants:\n  ci: {home: isolated}\n  vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv: {home: isolated}'
pv_name() { printf '%*s' "$1" '' | tr ' ' a; }
pv_plan() { (cd "$nl/w" && pv_py plan --start . --home "$pv_host" "$@" 2>&1); }
a57="$(pv_name 57)"; a58="$(pv_name 58)"
assert_contains "name: per-agent home at 63 chars accepted" "$(pv_plan --agent "$a57")" "$nl/.silo-homes/agent-$a57"
out="$(pv_plan --agent "$a58")"; rc=$?
assert_eq       "name: per-agent home at 64 chars exits 2 at plan" "2" "$rc"
assert_contains "name: per-agent home at 64 chars refused at plan" "$out" "is 64 characters, over the 63-character limit"
a54="$(pv_name 54)"; a55="$(pv_name 55)"
assert_contains "name: isolated per-agent home at 63 chars accepted" \
  "$(pv_plan --variant ci --agent "$a54")" "$nl/.silo-homes/ci.agent-$a54"
assert_contains "name: isolated per-agent home at 64 chars refused at plan" \
  "$(pv_plan --variant ci --agent "$a55")" "is 64 characters, over the 63-character limit"
v32="vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv"; a24="$(pv_name 24)"; a25="$(pv_name 25)"
assert_contains "name: longest variant + agent at 63 chars accepted" \
  "$(pv_plan --variant "$v32" --agent "$a24")" "$nl/.silo-homes/$v32.agent-$a24"
assert_contains "name: longest variant + agent at 64 chars refused at plan" \
  "$(pv_plan --variant "$v32" --agent "$a25")" "is 64 characters, over the 63-character limit"
pv_py prepare --tree "$nl" --project-home "$nl/.silo-homes/agent-$a57" >/dev/null 2>&1
assert          "name: prepare accepts the 63-char home" test -d "$nl/.silo-homes/agent-$a57"
out="$(pv_py prepare --tree "$nl" --project-home "$nl/.silo-homes/agent-$a58" 2>&1)"
assert_contains "name: prepare uses the same limit" "$out" "is 64 characters, over the 63-character limit"
assert          "name: prepare created no 64-char home" test ! -e "$nl/.silo-homes/agent-$a58"

# selection: env, CLI token, default_variant, `default`
sel="$pv_root/sel"
pv_tree "$sel" "$pv_base"$'\nvariants:\n  ci: {image: example/ci:1, home: isolated}\n  dev: {home: per-agent}'
out="$(SILOAI_VARIANT=ci pv_dry "$sel/w" claude)"
assert_contains "select: env picks the variant home" "$out" "-v $sel/.silo-homes/ci:/home/dev "
assert_contains "select: variant image used" "$out" " example/ci:1 claude"
assert_contains "select: dry run prints the effective policy" "$out" "variant=ci home_mode=isolated harden=false network=open snapshot=true inherit=true"
assert_contains "select: SILOAI_IMAGE still wins" "$(SILOAI_VARIANT=ci SILOAI_IMAGE=env:2 pv_dry "$sel/w" claude)" " env:2 claude"
assert_contains "select: isolated home shared by agents of the variant" "$(SILOAI_VARIANT=ci pv_dry "$sel/w" codex)" "-v $sel/.silo-homes/ci:/home/dev "
assert_contains "select: variant per-agent home" "$(SILOAI_VARIANT=dev pv_dry "$sel/w" codex)" "-v $sel/.silo-homes/agent-codex:/home/dev "
assert_contains "select: no selection = project default" "$(pv_dry "$sel/w" claude)" "-v $sel/.silo-home:/home/dev "
out="$(SILOAI_VARIANT=prod pv_dry "$sel/w" claude)"; rc=$?
assert_eq       "select: unknown variant exits 2" "2" "$rc"
assert_contains "select: unknown variant lists defined ones" "$out" "unknown variant 'prod' (defined in silo.yaml: ci, dev"
assert_contains "select: silo @ci passes --variant" "$(cd "$sel/w" && SILOAI_DRYRUN=1 "$REPO/silo" @ci c 2>&1)" "run.sh --variant ci -- claude"
assert_contains "select: run.sh --variant equals SILOAI_VARIANT" "$(pv_dry "$sel/w" --variant=ci claude)" "-v $sel/.silo-homes/ci:/home/dev "
out="$(cd "$sel/w" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE HOME="$pv_host" "$REPO/silo" @ci c 2>&1)"; rc=$?
assert_eq       "silo dry run: exit 0" "0" "$rc"
assert_contains "silo dry run: prints the effective policy" "$out" "variant=ci home_mode=isolated harden=false network=open"
assert_contains "silo dry run: shows the variant home mount" "$out" "-v $sel/.silo-homes/ci:/home/dev "
out="$(cd "$sel/w" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE HOME="$pv_host" "$REPO/silo" c 2>&1)"
assert_contains "silo dry run: project default planned without a token" "$out" "variant=default home_mode=shared"
out="$(cd "$sel/w" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE HOME="$pv_host" "$REPO/silo" @prod c 2>&1)"; rc=$?
assert_eq       "silo dry run: unknown variant exits 2" "2" "$rc"
assert_contains "silo dry run: unknown variant message" "$out" "unknown variant 'prod'"
out="$(cd "$sel/w" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=legacy HOME="$pv_host" "$REPO/silo" @ci c 2>&1)"; rc=$?
assert_eq       "silo dry run: variant with forced legacy exits 2" "2" "$rc"
assert_contains "silo dry run: variant with forced legacy refused" "$out" "needs a project tree"
assert_eq       "silo dry run: legacy launches still print only the wrapper" "1" \
  "$(cd "$sel/w" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=legacy HOME="$pv_host" "$REPO/silo" c 2>&1 | wc -l)"
# ticket-194: a subcommand after an agent names the misplaced subcommand and blames the right token
for sc in "pi init|pi|init" "claude build|claude|build" "c codex stop|codex|stop" "vm pi snapshot|pi|snapshot"; do
  IFS='|' read -r sc_args sc_blame sc_last <<<"$sc"
  # shellcheck disable=SC2086
  out="$(cd "$sel/w" && SILOAI_DRYRUN=1 "$REPO/silo" $sc_args 2>&1)"; rc=$?
  assert_eq       "select: '$sc_args' exits 2" "2" "$rc"
  assert_contains "select: '$sc_args' names the subcommand" "$out" "'$sc_last' is a silo subcommand, not an agent, so '$sc_blame' cannot precede it"
  assert_contains "select: '$sc_args' hints agent -- args" "$out" "silo $sc_blame -- $sc_last"
  assert_absent   "select: '$sc_args' does not blame an environment token" "$out" "unknown environment token"
done
assert_contains "select: unknown non-agent token keeps the environment error" "$(cd "$sel/w" && SILOAI_DRYRUN=1 "$REPO/silo" bogus init 2>&1)" "unknown environment token 'bogus'"
out="$(cd "$sel/w" && SILOAI_DRYRUN=1 "$REPO/silo" c ls 2>&1)"; rc=$?
assert_absent   "select: 'c ls' is not intercepted" "$out" "silo subcommand"
assert_absent   "select: 'c ls' has no environment error" "$out" "unknown environment token"
assert_eq       "select: 'pi -- init' is not refused" "" "$(cd "$sel/w" && SILOAI_DRYRUN=1 "$REPO/silo" pi -- init 2>&1 | grep 'silo subcommand')"
assert_contains "select: valid dry run keeps its argv" "$(cd "$sel/w" && SILOAI_DRYRUN=1 "$REPO/silo" claude -- init 2>&1)" " claude init"
assert_contains "select: silo rejects a bare @" "$(cd "$sel/w" && SILOAI_DRYRUN=1 "$REPO/silo" @ c 2>&1)" "unknown environment token '@'"
assert_contains "select: variant with a forced legacy profile refused" \
  "$(cd "$sel/w" && SILOAI_DRYRUN=1 SILOAI_VARIANT=ci SILOAI_DATA_PROFILE=legacy HOME="$pv_host" "$REPO/run.sh" claude 2>&1)" \
  "variant 'ci' needs a project tree"
assert_contains "select: variant outside a project tree refused" \
  "$(cd "$pv_host" && SILOAI_DRYRUN=1 SILOAI_VARIANT=ci env -u SILOAI_DATA_PROFILE HOME="$pv_host" "$REPO/run.sh" claude 2>&1)" \
  "needs a project tree"
assert_contains "select: isolated tier with a variant refused" \
  "$(cd "$sel/w" && SILOAI_DRYRUN=1 SILOAI_VARIANT=ci SILOAI_ISOLATED=1 env -u SILOAI_DATA_PROFILE HOME="$pv_host" "$REPO/run.sh" claude 2>&1)" \
  "needs a project tree"
pv_tree "$sel" "$pv_base"$'\ndefault_variant: ci\nvariants:\n  ci: {home: isolated}'
assert_contains "select: default_variant applies" "$(pv_dry "$sel/w" claude)" "variant=ci home_mode=isolated"
assert_contains "select: SILOAI_VARIANT=default overrides it" "$(SILOAI_VARIANT=default pv_dry "$sel/w" claude)" "-v $sel/.silo-home:/home/dev "

# build preflight: fires for the tag `silo build` produces, wherever it was configured; any other
# ref reaches the runtime (ticket-103, ticket-104).
# A stub podman reports every image as missing and logs the run it would start.
pf="$pv_root/preflight"; pf_bin="$pv_root/pf-bin"; mkdir -p "$pf_bin"
fake_runtime "$pf_bin/podman" 'case "$1 $2" in "image inspect") exit 1 ;; esac
echo "stub-podman $*"'
pf_tag="silo-pf-$(printf '%s' "$(cd "$pv_root" && pwd -P)/preflight" | sha256sum | cut -d' ' -f1):latest"
pv_tree "$pf" "$pv_base"$'\nname: pf\nvariants:\n  ci: {image: "silo-registry.example/team/ci:1", home: isolated}\n  own: {image: "'"$pf_tag"$'", home: isolated}\n  plain: {home: isolated}'
printf 'FROM scratch\n' > "$pf/.silo/Containerfile"
pv_real() { (cd "$pf/w" && env -u SILOAI_DATA_PROFILE PATH="$pf_bin:$PATH" SILOAI_RUNTIME=podman HOME="$pv_host" "$@" </dev/null 2>&1); }
out="$(pv_real SILOAI_VARIANT=ci "$REPO/run.sh" true)"
assert_absent   "preflight: explicit silo- variant ref not blocked" "$out" "is not built"
assert_contains "preflight: explicit variant ref reaches the runtime" "$out" "silo-registry.example/team/ci:1"
out="$(pv_real "$REPO/run.sh" true)"; rc=$?
assert_eq       "preflight: derived project tag still checked (exit 2)" "2" "$rc"
assert_contains "preflight: derived project tag still checked" "$out" "project image $pf_tag is not built; run: silo build"
out="$(pv_real SILOAI_VARIANT=own "$REPO/run.sh" true)"; rc=$?
assert_eq       "preflight: variant image equal to the derived tag checked (exit 2)" "2" "$rc"
assert_contains "preflight: variant image equal to the derived tag checked" "$out" "project image $pf_tag is not built; run: silo build"
assert_contains "preflight: variant without an image still checks the derived tag" \
  "$(pv_real SILOAI_VARIANT=plain "$REPO/run.sh" true)" "project image $pf_tag is not built"
out="$(pv_real SILOAI_IMAGE="$pf_tag" "$REPO/run.sh" true)"; rc=$?
assert_eq       "preflight: SILOAI_IMAGE equal to the derived tag checked (exit 2)" "2" "$rc"
assert_contains "preflight: SILOAI_IMAGE equal to the derived tag checked" "$out" "project image $pf_tag is not built; run: silo build"
out="$(pv_real SILOAI_IMAGE=silo-other:latest "$REPO/run.sh" true)"
assert_absent   "preflight: SILOAI_IMAGE with another tag not blocked" "$out" "is not built"
assert_contains "preflight: SILOAI_IMAGE with another tag reaches the runtime" "$out" "silo-other:latest"
pv_tree "$pf" "$pv_base"$'\nname: pf\nimage: "'"$pf_tag"$'"\nvariants:\n  ci: {image: "silo-registry.example/team/ci:1", home: isolated}\n  plain: {home: isolated}'
out="$(pv_real "$REPO/run.sh" true)"; rc=$?
assert_eq       "preflight: top-level image equal to the derived tag checked (exit 2)" "2" "$rc"
assert_contains "preflight: top-level image equal to the derived tag checked" "$out" "project image $pf_tag is not built; run: silo build"
assert_contains "preflight: variant without an image under that top-level image checked" \
  "$(pv_real SILOAI_VARIANT=plain "$REPO/run.sh" true)" "project image $pf_tag is not built"
out="$(pv_real SILOAI_VARIANT=ci "$REPO/run.sh" true)"
assert_absent   "preflight: explicit variant ref under a top-level image not blocked" "$out" "is not built"
assert_contains "preflight: explicit variant ref under a top-level image reaches the runtime" "$out" "silo-registry.example/team/ci:1"
pv_tree "$pf" "$pv_base"$'\nname: pf\nimage: "silo-other:latest"'
out="$(pv_real "$REPO/run.sh" true)"
assert_absent   "preflight: top-level image with another tag not blocked" "$out" "is not built"
assert_contains "preflight: top-level image with another tag reaches the runtime" "$out" "silo-other:latest"
# silo build refuses a symlinked Containerfile, so `run: silo build` could not help there.
mv "$pf/.silo/Containerfile" "$pv_root/pf-Containerfile"; ln -s "$pv_root/pf-Containerfile" "$pf/.silo/Containerfile"
pv_tree "$pf" "$pv_base"$'\nname: pf\nimage: "'"$pf_tag"$'"'
out="$(pv_real "$REPO/run.sh" true)"
assert_absent   "preflight: symlinked Containerfile, top-level derived tag not blocked" "$out" "is not built"
assert_contains "preflight: symlinked Containerfile, top-level derived tag reaches the runtime" "$out" "$pf_tag"
pv_tree "$pf" "$pv_base"$'\nname: pf'
out="$(pv_real "$REPO/run.sh" true)"
assert_absent   "preflight: symlinked Containerfile, implicit derived tag not blocked" "$out" "is not built"
assert_contains "preflight: symlinked Containerfile, implicit derived tag still launched" "$out" "$pf_tag"
rm "$pf/.silo/Containerfile"; mv "$pv_root/pf-Containerfile" "$pf/.silo/Containerfile"

# inherit: ancestor .silo-home overlay on/off
inh="$pv_root/anc"; mkdir -p "$inh/.silo-home/.config/tool"; chmod 700 "$inh/.silo-home"
echo far > "$inh/.silo-home/.config/tool/rc"
pv_tree "$inh/tree" "$pv_base"
assert_contains "inherit: default copies from the ancestor" "$(pv_dry "$inh/tree/w" claude)" "would copy: $inh/.silo-home/.config/tool/rc"
pv_tree "$inh/tree" "$pv_base"$'\ninherit: false'
out="$(pv_dry "$inh/tree/w" claude)"
assert_absent   "inherit: false disables the overlay" "$out" "$inh/.silo-home/.config/tool/rc"
assert_contains "inherit: false shown in the policy" "$out" "inherit=false"
pv_py prepare --tree "$inh/tree" --inherit false >/dev/null 2>&1
assert "inherit: false copies nothing on prepare" test ! -e "$inh/tree/.silo-home/.config/tool/rc"

# home: none — ephemeral tmpfs, nothing on disk
eph="$pv_root/eph"
pv_tree "$eph" "$pv_base"$'\nvariants:\n  tmp: {home: none}'
out="$(SILOAI_VARIANT=tmp pv_dry "$eph/w" claude)"
assert_contains "none: tmpfs home" "$out" "--tmpfs /home/dev:rw\\,nosuid\\,nodev\\,exec\\,size=4g\\,mode=0700\\,U"
assert_absent   "none: no host home mount" "$out" ":/home/dev "
assert_contains "none: policy line" "$out" "home_mode=none harden=false network=open snapshot=false inherit=false"
assert_contains "none: docker tmpfs owned by the host uid" \
  "$(SILOAI_RUNTIME=docker SILOAI_VARIANT=tmp pv_dry "$eph/w" claude)" "uid=$(id -u)\\,gid=$(id -g)"
assert_contains "none: Apple container refused with the doc anchor" \
  "$(SILOAI_RUNTIME=container SILOAI_VARIANT=tmp pv_dry "$eph/w" claude)" "docs/docker-and-apple-container.md#apple-container-not-supported-yet"
assert_contains "none: docker desktop tmpfs owned by uid 1000" \
  "$(SILOAI_RUNTIME=docker SILOAI_DOCKER_DESKTOP=1 SILOAI_VARIANT=tmp pv_dry "$eph/w" claude)" "uid=1000\\,gid=1000"
assert "none: no home directories created" test ! -e "$eph/.silo-home" -a ! -e "$eph/.silo-homes"

# harden/network: same runtime flags as the scoped implementation
hd="$pv_root/hd"
pv_tree "$hd" "$pv_base"$'\nvariants:\n  locked: {home: isolated, harden: true, network: none}\n  hard: {harden: true}\n  gw: {home: isolated, harden: true, network: gateway}'
pv_flags() { printf '%s\n' "$1" | grep -o -- '--read-only.*--security-opt=no-new-privileges.*--tmpfs /run[^ ]*\( --network=none\)\?'; }
proj="$(SILOAI_VARIANT=locked pv_dry "$hd/w" claude)"
scoped="$(cd "$hd/w" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=scoped SILOAI_DATA_HARDEN=true SILOAI_DATA_NETWORK=none HOME="$pv_host" "$REPO/run.sh" claude 2>&1)"
assert_contains "harden: variant gets --network=none" "$proj" "--network=none"
assert_eq "harden: variant flags equal scoped harden+none flags" "$(pv_flags "$scoped")" "$(pv_flags "$proj")"
assert "harden: flags non-empty" test -n "$(pv_flags "$proj")"
assert_absent "harden: label=disable dropped as in scoped" "$proj" "label=disable"
proj="$(SILOAI_VARIANT=hard pv_dry "$hd/w" claude)"
scoped="$(cd "$hd/w" && SILOAI_DRYRUN=1 SILOAI_DATA_PROFILE=scoped SILOAI_DATA_HARDEN=true HOME="$pv_host" "$REPO/run.sh" claude 2>&1)"
assert_eq "harden: open-network variant flags equal scoped harden flags" "$(pv_flags "$scoped")" "$(pv_flags "$proj")"
assert_contains "harden: open network gets an explicit private namespace" "$proj" "--network=private"
assert_contains "project: podman host environment off" "$proj" "--env-host=false"
assert_absent   "project: podman proxy forwarding kept for deliberately exported proxies" "$proj" "--http-proxy"
assert_contains "project: podman mounts.conf injection off" "$proj" "podman --default-mounts-file=/dev/null run --rm"
# ticket-159: scoped, isolated and project launches share the host-default isolation flags; only an explicit
# legacy launch (either tier) keeps the runtime's containers.conf/mounts.conf defaults.
pv_iso_flags() { printf '%s\n' "$1" | grep -o -- '^podman --default-mounts-file=/dev/null run\|--env-host=false' | tr '\n' ' '; }
pv_iso_want="podman --default-mounts-file=/dev/null run --env-host=false "
pv_adhoc="$pv_root/adhoc"; mkdir -p "$pv_adhoc"
pv_adhoc_dry() { (cd "$pv_adhoc" && env -u SILOAI_DATA_PROFILE SILOAI_DRYRUN=1 SILOAI_RUNTIME=podman SILOAI_PODMAN_REMOTE=0 \
  HOME="$pv_host" "$@" "$REPO/run.sh" claude 2>&1); }
pv_adhoc_iso() { (cd "$pv_adhoc" && env -u SILOAI_DATA_PROFILE SILOAI_DRYRUN=1 SILOAI_RUNTIME=podman SILOAI_PODMAN_REMOTE=0 \
  HOME="$pv_host" "$@" "$REPO/run.sh" --isolated -- claude 2>&1); }
proj="$(SILOAI_RUNTIME=podman SILOAI_PODMAN_REMOTE=0 pv_dry "$hd/w" claude)"
assert_eq "isolation flags: project dry run"                  "$pv_iso_want" "$(pv_iso_flags "$proj")"
assert_eq "isolation flags: default (scoped) ad-hoc dry run"  "$pv_iso_want" "$(pv_iso_flags "$(pv_adhoc_dry)")"
assert_eq "isolation flags: explicit scoped dry run"          "$pv_iso_want" "$(pv_iso_flags "$(pv_adhoc_dry SILOAI_DATA_PROFILE=scoped)")"
assert_eq "isolation flags: scoped harden+none dry run"       "$pv_iso_want" \
  "$(pv_iso_flags "$(pv_adhoc_dry SILOAI_DATA_PROFILE=scoped SILOAI_DATA_HARDEN=true SILOAI_DATA_NETWORK=none)")"
assert_eq "isolation flags: isolated tier dry run"            "$pv_iso_want" "$(pv_iso_flags "$(pv_adhoc_iso)")"
pv_legacy_iso="$(pv_adhoc_iso SILOAI_DATA_PROFILE=legacy)"
assert_contains "isolation flags: isolated legacy dry run reaches the argv" "$pv_legacy_iso" "podman run --rm"
assert_absent   "isolation flags: isolated tier under explicit legacy keeps runtime defaults" "$pv_legacy_iso" "-host=false"
pv_legacy="$(pv_adhoc_dry SILOAI_DATA_PROFILE=legacy)"
assert_contains "isolation flags: legacy dry run reaches the argv" "$pv_legacy" "podman run --rm"
assert_absent   "isolation flags: explicit legacy keeps runtime defaults (no --env-host)" "$pv_legacy" "--env-host"
assert_absent   "isolation flags: explicit legacy keeps runtime defaults (no --default-mounts-file)" "$pv_legacy" "--default-mounts-file"
pv_docker="$(pv_adhoc_dry SILOAI_RUNTIME=docker SILOAI_DATA_PROFILE=scoped)"
assert_contains "isolation flags: docker scoped dry run reaches the argv" "$pv_docker" "docker run --rm"
assert_absent   "isolation flags: docker has no podman-only flags" "$pv_docker" "-host=false"
pv_remote="$(pv_adhoc_dry SILOAI_PODMAN_REMOTE=1 SILOAI_DATA_PROFILE=scoped)"
assert_contains "isolation flags: remote scoped dry run reaches the argv" "$pv_remote" "podman run --rm"
assert_absent   "isolation flags: remote client gets no local-only flags" "$pv_remote" "--env-host"
out="$(SILOAI_VARIANT=gw pv_dry "$hd/w" claude)"; rc=$?
assert_eq       "gateway: no socket grant exits 2" "2" "$rc"
assert_contains "gateway: same message as scoped" "$out" "gateway requires a scoped non-isolated socket grant"
pv_sockdir="$pv_root/gwctl"; mkdir -m 700 "$pv_sockdir"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$pv_sockdir/gw.sock"; chmod 600 "$pv_sockdir/gw.sock"
out="$(SILOAI_VARIANT=gw SILOAI_GATEWAY_SOCKET="$pv_sockdir/gw.sock" pv_dry "$hd/w" claude)"
assert_contains "gateway: socket mounted" "$out" "-v $pv_sockdir/gw.sock:/run/siloai-gateway.sock:ro"
assert_contains "gateway: transport wrapper" "$out" "/opt/siloai-transport.py run --socket /run/siloai-gateway.sock --"
assert_contains "gateway: network none underneath" "$out" "--network=none"
out="$(SILOAI_RUNTIME=docker SILOAI_DOCKER_DESKTOP=1 SILOAI_VARIANT=gw SILOAI_GATEWAY_SOCKET="$pv_sockdir/gw.sock" pv_dry "$hd/w" claude)"; rc=$?
assert_eq       "gateway: refused on Docker Desktop (exit 2)" "2" "$rc"
assert_contains "gateway: Docker Desktop refusal message" "$out" "network: gateway is not supported on macOS or Docker Desktop"
mk_cfg <<EOF
[defaults]
data_gateway_socket = "$pv_sockdir/gw.sock"
EOF
assert_contains "gateway: host data_gateway_socket grant used" "$(SILOAI_VARIANT=gw pv_dry "$hd/w" claude)" "-v $pv_sockdir/gw.sock:/run/siloai-gateway.sock:ro"
assert_eq "gateway: host grant ignored without a gateway variant" "0" "$(pv_dry "$hd/w" claude >/dev/null; echo $?)"
clr_cfg
assert_contains "gateway: env socket without gateway refused" \
  "$(SILOAI_GATEWAY_SOCKET="$pv_sockdir/gw.sock" pv_dry "$hd/w" claude)" "gateway socket requires gateway networking"
assert_contains "harden: Apple container refused with the doc anchor" \
  "$(SILOAI_RUNTIME=container SILOAI_VARIANT=hard pv_dry "$hd/w" claude)" "docs/docker-and-apple-container.md#apple-container-not-supported-yet"
assert_contains "harden: host data_harden still refused in project mode" \
  "$(SILOAI_DATA_HARDEN=true pv_dry "$hd/w" claude)" "set harden/network in a silo.yaml variant"
assert_contains "harden: required capability satisfied by the variant" \
  "$(SILOAI_VARIANT=locked pv_dry "$hd/w" claude)" "--network=none"
mk_cfg <<'EOF'
[defaults]
data_require = "runtime-hardening"
EOF
assert_contains "harden: required capability missing without the variant" "$(pv_dry "$hd/w" claude)" "unsupported required data capability: runtime-hardening"
assert_eq "harden: required capability met by a hardened variant" "0" "$(SILOAI_VARIANT=hard pv_dry "$hd/w" claude >/dev/null; echo $?)"
clr_cfg

# overlap and symlink refusals for the new homes
ov="$pv_root/ov"
pv_tree "$ov" "$pv_base"$'\nhome_mode: per-agent'
mkdir -p "$ov/.silo-homes/agent-claude/sub"
out="$(pv_dry "$ov/.silo-homes/agent-claude/sub" claude)"
assert_contains "refuse: workspace inside .silo-homes" "$out" "is inside $ov/.silo-homes"
pv_tree "$ov/inner" "$pv_base"
mkdir -p "$ov/inner/.silo-homes"
out="$(cd "$ov/inner" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE HOME="$pv_host" "$REPO/run.sh" claude 2>&1)"
assert_contains "refuse: workspace containing .silo dirs" "$out" "contains $ov/inner/.silo"
rm -rf "$ov/.silo-homes/agent-claude"; ln -s "$pv_root/elsewhere" "$ov/.silo-homes/agent-claude"
assert_contains "refuse: symlinked agent home" "$(pv_dry "$ov/w" claude)" "must be real directories, not symlinks"
rm -rf "$ov/.silo-homes"; ln -s "$pv_root/elsewhere" "$ov/.silo-homes"
assert_contains "refuse: symlinked .silo-homes" "$(pv_dry "$ov/w" claude)" "must be real directories, not symlinks"
rm -f "$ov/.silo-homes"
pv_tree "$pv_host/.ssh/proj" "$pv_base"$'\nhome_mode: per-agent'
assert_contains "refuse: per-agent home inside a private host dir" "$(pv_dry "$pv_host/.ssh/proj/w" claude)" "inside the private host directory"

# silo home sync seeds per-agent and snapshot-enabled variant homes
sy="$pv_root/sync"; mkdir -p "$pv_host/dots/.config/kak"; echo 'set x' > "$pv_host/dots/.config/kak/kakrc"
mkdir -p "$pv_host/.config"; ln -sfn ../dots/.config/kak "$pv_host/.config/kak"
pv_tree "$sy" "$pv_base"$'\nhome_mode: per-agent\nvariants:\n  ci: {home: isolated}\n  bare: {home: isolated, snapshot: false}\nsnapshot:\n  roots: [~/dots]\n  paths: [~/.config/kak/]'
pv_py prepare --tree "$sy" --project-home "$sy/.silo-homes/agent-claude" --seed true 2>"$pv_root/seed.err" >/dev/null
assert_contains "sync: new per-agent home hints at sync" "$(cat "$pv_root/seed.err")" "run \`silo home sync\` to seed it"
mkdir -m 700 "$sy/.silo-homes/ci.agent-claude" "$sy/.silo-homes/bare.agent-claude"
out="$(cd "$sy/w" && HOME="$pv_host" "$REPO/silo" home sync 2>&1)"; rc=$?
assert_eq       "sync: exit 0" "0" "$rc"
assert_eq       "sync: shared home seeded" "set x" "$(cat "$sy/.silo-home/.config/kak/kakrc" 2>/dev/null)"
assert_eq       "sync: per-agent home seeded" "set x" "$(cat "$sy/.silo-homes/agent-claude/.config/kak/kakrc" 2>/dev/null)"
assert_eq       "sync: snapshot variant home seeded" "set x" "$(cat "$sy/.silo-homes/ci.agent-claude/.config/kak/kakrc" 2>/dev/null)"
assert          "sync: snapshot: false home left alone" test ! -e "$sy/.silo-homes/bare.agent-claude/.config/kak"
assert          "sync: per-home manifest inside .silo" test -f "$sy/.silo/snapshot-manifests/agent-claude.yaml"
assert_contains "sync: summary per home" "$out" "$sy/.silo-homes/agent-claude: 1 added"
assert          "sync: missing agent homes not created" test ! -e "$sy/.silo-homes/agent-codex"
out="$(cd "$sy/w" && HOME="$pv_host" "$REPO/silo" home sync 2>&1)"
assert_contains "sync: idempotent for variant homes" "$out" "$sy/.silo-homes/ci.agent-claude: 0 added, 0 changed, 0 removed"
so="$pv_root/optout"
pv_tree "$so" "$pv_base"$'\nvariants:\n  lean: {home: per-agent, snapshot: false}\nsnapshot:\n  roots: [~/dots]\n  paths: [~/.config/kak/]'
mkdir -p -m 700 "$so/.silo-homes/agent-claude"
(cd "$so/w" && HOME="$pv_host" "$REPO/silo" home sync >/dev/null 2>&1)
assert_eq "sync: accepted per-agent opt-out seeds the shared home" "set x" "$(cat "$so/.silo-home/.config/kak/kakrc" 2>/dev/null)"
assert    "sync: accepted per-agent opt-out stays unseeded" test ! -e "$so/.silo-homes/agent-claude/.config/kak"

# live: two agents in per-agent mode do not see each other's files; home: none leaves nothing behind.
# Real HOME here: rootless podman finds its image store through it; project mode mounts nothing from it.
pv_image="$(SILOAI_LAYER=base siloai_image 2>/dev/null)"
if ! have_cmd podman; then
  skip "live: per-agent homes are isolated" "podman not installed"
elif ! have_image "$pv_image"; then
  skip "live: per-agent homes are isolated" "image $pv_image not built"
else
  lv="$pv_root/live"
  pv_tree "$lv" "$pv_base"$'\nhome_mode: per-agent\nvariants:\n  tmp: {home: none}\n  iso: {home: isolated}\n  locked: {home: isolated, harden: true, network: none}'
  pv_live() { (cd "$lv/w" && env -u SILOAI_DATA_PROFILE SILOAI_IMAGE="$pv_image" "$@" </dev/null 2>/dev/null); }
  pv_live SILOAI_HOME_AGENT=claude "$REPO/run.sh" bash -c 'echo claude-only > ~/marker' >/dev/null
  pv_live SILOAI_HOME_AGENT=codex "$REPO/run.sh" bash -c 'echo codex-only > ~/marker' >/dev/null
  assert_eq "live: claude home keeps its own marker" "claude-only" \
    "$(pv_live SILOAI_HOME_AGENT=claude "$REPO/run.sh" bash -c 'cat ~/marker')"
  assert_eq "live: codex home does not see claude's marker" "codex-only" \
    "$(pv_live SILOAI_HOME_AGENT=codex "$REPO/run.sh" bash -c 'cat ~/marker')"
  assert_eq "live: neither agent can reach the other home" "absent" \
    "$(pv_live SILOAI_HOME_AGENT=claude "$REPO/run.sh" bash -c "test -e '$lv/.silo-homes/agent-codex' && echo present || echo absent")"
  pv_live SILOAI_VARIANT=iso SILOAI_HOME_AGENT=claude "$REPO/run.sh" bash -c 'echo claude-iso > ~/marker' >/dev/null
  assert_eq "live: isolated variant keeps codex out of claude's home" "none" \
    "$(pv_live SILOAI_VARIANT=iso SILOAI_HOME_AGENT=codex "$REPO/run.sh" bash -c 'cat ~/marker 2>/dev/null || echo none')"
  before="$(find "$lv" | sort)"
  assert_eq "live: home none is writable in the container" "ephemeral" \
    "$(pv_live SILOAI_VARIANT=tmp "$REPO/run.sh" bash -c 'echo ephemeral > ~/marker && cat ~/marker')"
  assert_eq "live: home none leaves nothing on disk" "$before" "$(find "$lv" | sort)"
  assert_eq "live: hardened variant has no network and a read-only root" "no-net ro" \
    "$(pv_live SILOAI_VARIANT=locked "$REPO/run.sh" bash -c '{ getent hosts example.com >/dev/null && echo net || echo no-net; } | tr "\n" " "; touch /etc/x 2>/dev/null && echo rw || echo ro')"
fi

if [ "$pv_test_standalone" = 1 ]; then
  t_summary
  exit $?
fi
