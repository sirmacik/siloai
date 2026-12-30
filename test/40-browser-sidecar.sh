#!/usr/bin/env bash
# 40-browser-sidecar.sh — browser sidecar (ticket-095): silo.yaml `browser:`, network-policy refusals,
# tree-keyed resource names, MCP seeding for claude/pi/codex (merge, repair, home reset), templates,
# and pins, and (live) a Playwright MCP and a chrome-devtools MCP navigate + screenshot
# from inside the project agent container, proxy and mounts.conf credential isolation, a private netns
# and no launcher environment under a hostile containers.conf (ticket-105), volume and spec ownership,
# readiness and concurrent recovery of a stopped sidecar, a join bound to the validated sidecar ID
# (ticket-106), and a teardown that removes only this run's agent and helper processes.
# Standalone: bash test/40-browser-sidecar.sh   (test.sh quick sources it with SILOAI_BROWSER_OFFLINE=1)
#   SILO_TEST_IMAGE   agent image for the live part (default silo-silo:latest)

bs_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  bs_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

bs_root="$(mktemp -d)"; T_TMP+=("$bs_root")
bs_root="$(cd "$bs_root" && pwd -P)"
bs_host="$bs_root/host-home"; mkdir -p "$bs_host"
bs_tree() {
  mkdir -p "$1/.silo" "$1/w"
  printf '%s\n' "$2" > "$1/.silo/silo.yaml"
  chmod 600 "$1/.silo/silo.yaml"
}
bs_run() { local dir="$1"; shift; (cd "$dir" && env -u SILOAI_DATA_PROFILE HOME="$bs_host" "$REPO/run.sh" "$@" 2>&1); }
bs_dry() { local dir="$1"; shift; SILOAI_DRYRUN=1 bs_run "$dir" "$@"; }
bs_silo() { local dir="$1"; shift; (cd "$dir" && env -u SILOAI_DATA_PROFILE HOME="$bs_host" "$REPO/silo" "$@" 2>&1); }
bs_names() {
  local tree="$1" key
  key="$2-$(printf '%s' "$tree" | sha256sum | cut -c1-10)"
  case "$3" in
    container) printf 'silo-browser-%s\n' "$key" ;;
    image) printf 'localhost/silo-browser/%s:latest\n' "$key" ;;
    volume) printf 'silo-browser-%s-data\n' "$key" ;;
    network) printf 'silo-browser-%s-net\n' "$key" ;;
  esac
}
bs_base=$'version: 1\nworkspace: cwd\nname: bsfix'

BS_AGENTS=(); BS_PIDS=(); BS_AGENT_PIDS=()
# bs_rm_owned container|volume|network NAME LABEL [KEY] — removes NAME only while its KEY label
# (default io.siloai.browser.tree) is LABEL (this run's unique tree path), and never force-removes a
# volume or network, so nothing that still uses them is removed along with them.
bs_rm_owned() {
  local kind="$1" name="$2" want="$3" key="${4:-io.siloai.browser.tree}" format
  format="{{index .Labels \"$key\"}}"
  [ "$kind" != container ] || format="{{index .Config.Labels \"$key\"}}"
  [ -n "$want" ] && [ "$(podman "$kind" inspect --format "$format" "$name" 2>/dev/null)" = "$want" ] || return 0
  case "$kind" in
    container) podman rm -f -t 0 "$name" >/dev/null 2>&1 ;;
    volume)    podman volume rm "$name" >/dev/null 2>&1 ;;
    network)   podman network rm "$name" >/dev/null 2>&1 ;;
  esac
}
bs_reap_helpers() {
  local pid
  for pid in ${BS_PIDS[@]+"${BS_PIDS[@]}"}; do kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; done
  BS_PIDS=()
}
# Removes only what this run created: helper processes and agent containers by their own PID and ID,
# and containers, volumes, networks and the image that carry this run's unique tree path or project
# name in their labels.
bs_live_cleanup() {
  bs_reap_selftests
  bs_reap_helpers
  [ -n "${bs_ltree:-}" ] || return 0
  local id label
  bs_reap_agents
  for id in ${BS_AGENTS[@]+"${BS_AGENTS[@]}"}; do podman rm -f -t 0 "$id" >/dev/null 2>&1; done
  for id in $(podman ps -a -q --no-trunc --filter "label=io.siloai.test.agent=$bs_ltree" 2>/dev/null); do
    bs_rm_owned container "$id" "$bs_ltree" io.siloai.test.agent
  done
  for id in $(podman ps -a -q --no-trunc --filter "label=io.siloai.browser.tree=$bs_ltree" 2>/dev/null); do
    bs_rm_owned container "$id" "$bs_ltree"
  done
  for label in "$bs_ltree" "$bs_ltree.foreign"; do
    for id in $(podman volume ls -q --filter "label=io.siloai.browser.tree=$label" 2>/dev/null); do
      bs_rm_owned volume "$id" "$label"
    done
    for id in $(podman network ls -q --filter "label=io.siloai.browser.tree=$label" 2>/dev/null); do
      bs_rm_owned network "$id" "$label"
    done
  done
  [ "$(podman image inspect --format '{{index .Labels "io.siloai.project"}}' "$bs_limage" 2>/dev/null)" != "$bs_lname" ] \
    || podman rmi "$bs_limage" >/dev/null 2>&1
  BS_AGENTS=()
}
# WARN: background jobs of a non-interactive shell ignore SIGINT, so Ctrl-C never reaches a helper;
# only this EXIT trap stops it.
bs_live_traps() { trap 'bs_live_cleanup; t_cleanup' EXIT; trap 'exit 130' INT TERM; }
# bs_gateway DIR LOG — the network_fixture gateway (it serves up to 10 minutes) with its PID registered
bs_gateway() {
  (cd "$REPO/test" && exec python3 -c 'import sys,time; from network_fixture import gateway
with gateway(sys.argv[1]) as path:
    print(path, flush=True); time.sleep(600)' "$1") > "$2" 2>&1 &
  BS_PIDS+=( "$!" )
  local n=0; while [ ! -S "$1/service.sock" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n+1)); done
}
# bs_fixture_agent IDFILE SIDECAR — the container ID the fixture agent wrote for itself, printed only
# while that container is in SIDECAR's network namespace
bs_fixture_agent() {
  local id sid; id="$(cat "$1" 2>/dev/null)"
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 0
  sid="$(podman container inspect --format '{{.Id}}' "$2" 2>/dev/null)" || return 0
  [ "$(podman container inspect --format '{{.HostConfig.NetworkMode}}' "$id" 2>/dev/null)" != "container:$sid" ] || echo "$id"
}
# bs_fixture_agent_start DIR CMD... — CMD from DIR in the background; every container it starts in
# another container's namespace carries io.siloai.test.agent=<this run's tree>, so cleanup finds the
# agent from its creation on, before the agent has reported its ID
bs_fixture_agent_start() {
  local dir="$1" wrap="$bs_root/agent-podman" real; shift
  real="$(command -v podman)"; mkdir -p "$wrap"
  cat > "$wrap/podman" <<WRAP
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in --network=container:*)
    if [ "\$1" = run ]; then set -- run --label "io.siloai.test.agent=$bs_ltree" "\${@:2}"
    elif [ "\$1" = --default-mounts-file=/dev/null ] && [ "\$2" = run ]; then
      set -- "\$1" run --label "io.siloai.test.agent=$bs_ltree" "\${@:3}"
    fi; break ;;
  esac
done
exec "$real" "\$@"
WRAP
  chmod +x "$wrap/podman"
  (cd "$dir" && PATH="$wrap:$PATH" exec "$@") </dev/null >/dev/null 2>&1 &
  BS_AGENT_PIDS+=( "$!" )
}
# WHY: KILL, not TERM: podman run forwards TERM to the container and keeps running, and a launcher
# still running could create its container after the sweep below. Only a PID that is still this
# shell's child is signalled.
bs_reap_agents() {
  local pid
  for pid in ${BS_AGENT_PIDS[@]+"${BS_AGENT_PIDS[@]}"}; do
    [ "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" != "$BASHPID" ] || kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  done
  BS_AGENT_PIDS=()
}
bs_fixture_agent_wait() {
  local agent="" n=0
  while [ -z "$agent" ] && [ "$n" -lt 60 ]; do
    agent="$(bs_fixture_agent "$1" "$2")"
    [ -n "$agent" ] || sleep 1; n=$((n+1))
  done
  echo "$agent"
}
# WHY: podman names a container's own ID in the source of its /etc/hostname mount and sets the
# hostname to its prefix; the agent reports it, so teardown removes exactly this agent.
bs_agent_script='id="$(sed -n "s|.*/overlay-containers/\([0-9a-f]\{64\}\)/userdata/hostname /etc/hostname .*|\1|p" /proc/self/mountinfo)"
  case "$id" in "$(hostname)"?*) echo "$id" > "$1" ;; esac; sleep 60'
# WHY: without other runs' fixture networks, so a concurrent run of this script does not change the list.
bs_networks() { podman network ls --format '{{.Name}}' 2>/dev/null | grep -v '^silo-browser-bslive-' | sort; }
bs_self="$REPO/test/40-browser-sidecar.sh"
BS_SELFTESTS=()
# bs_selftest_start VAR=VALUE... — this script in a self-test mode, in its own session, as bs_job.
# WHY: Ctrl-C of this shell never reaches a child in another session, and the child waits for files
# only this shell creates, so the traps that stop it are installed before it starts.
# WARN: INT and TERM are only noted until the child is registered: exiting between the launch and the
# registration would leave the child running. BS_SELFTEST_STARTUP_SIGNAL=1 (test only) sends this
# script TERM in that window and reports the child's PID in BS_SELFTEST_PIDFILE.
bs_selftest_start() {
  bs_saved_traps="$(trap -p EXIT INT TERM)"; bs_signalled=""
  trap 'bs_live_cleanup; t_cleanup' EXIT
  trap 'bs_signalled=1' INT TERM
  env "$@" setsid env --default-signal=INT,TERM bash "$bs_self" >/dev/null 2>&1 &
  bs_job=$!
  [ "${BS_SELFTEST_STARTUP_SIGNAL:-}" != 1 ] || { echo "$bs_job" > "$BS_SELFTEST_PIDFILE"; kill -TERM "$$"; }
  BS_SELFTESTS+=( "$bs_job" )
  bs_live_traps
  [ -z "$bs_signalled" ] || exit 130
}
# WHY: TERM, not KILL, so the child's own trap removes what it created; only a PID that is still this
# shell's child is signalled.
bs_reap_selftests() {
  local pid
  for pid in ${BS_SELFTESTS[@]+"${BS_SELFTESTS[@]}"}; do
    [ "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" != "$BASHPID" ] || kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  done
  BS_SELFTESTS=()
}
bs_selftest_finish() { bs_reap_selftests; trap - INT TERM; eval "$bs_saved_traps"; }
# bs_agent_left TREE [AGENT] — the agent and the containers and networks of that run still present
bs_agent_left() {
  { if [ -n "${2:-}" ] && podman container exists "$2"; then echo "$2"; fi
    podman ps -a -q --no-trunc --filter "label=io.siloai.test.agent=$1"
    podman ps -a -q --no-trunc --filter "label=io.siloai.browser.tree=$1"
    podman network ls -q --filter "label=io.siloai.browser.tree=$1"; } 2>/dev/null | grep . | sort -u
}
# bs_agent_sweep TREE [AGENT] — removes the agent the run reported only while it is still in the run's
# stand-in namespace, and the rest only by the run's labels
bs_agent_sweep() {
  local side; side="$(podman container inspect --format '{{.Id}}' "silo-browser-${1##*/}-side" 2>/dev/null)"
  [ -z "${2:-}" ] || [ -z "$side" ] \
    || [ "$(podman container inspect --format '{{.HostConfig.NetworkMode}}' "$2" 2>/dev/null)" != "container:$side" ] \
    || podman rm -f -t 0 "$2" >/dev/null 2>&1
  (BS_SELFTESTS=(); BS_PIDS=(); BS_AGENTS=(); BS_AGENT_PIDS=(); bs_ltree="$1"; bs_lname="${1##*/}"; bs_limage=""
   bs_live_cleanup)
}
# interruption, live: the fixture agent step of this script, signalled once the agent container
# exists but before the script has registered its ID, or left to exit normally, leaves no container
# or network; `hold` keeps it in the handshake and reports it in BS_SELFTEST_PIDFILE. Sets bs_result.
bs_agent_after() {
  local pidfile="$bs_root/agent-$1-$2.pid" script tree agent="" n=0 left
  bs_result=""
  bs_selftest_start BS_SELFTEST=agent BS_SELFTEST_PIDFILE="$pidfile" SILO_TEST_IMAGE="${SILO_TEST_IMAGE:-silo-silo:latest}"
  while [ ! -s "$pidfile" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n+1)); done
  if ! read -r script tree < "$pidfile" 2>/dev/null; then bs_result="selftest-not-started"; bs_selftest_finish; return; fi
  # The agent's self-reported ID, accepted only while that container is in the stand-in's namespace.
  n=0
  while [ -z "$agent" ] && [ "$n" -lt 60 ]; do
    agent="$(bs_fixture_agent "$tree/agent-id" "silo-browser-${tree##*/}-side")"
    [ -n "$agent" ] || sleep 1; n=$((n+1))
  done
  if [ -z "$agent" ]; then
    bs_result="agent-not-started"
    bs_selftest_finish
    [ "$2" != hold ] || echo "$$ $bs_job $tree" > "$BS_SELFTEST_PIDFILE"
  else
    case "$2" in
      group)  kill "-$1" -- "-$script" ;;
      script) kill "-$1" "$script" ;;
      exit)   : > "$pidfile.exit"; : > "$pidfile.go" ;;
      hold)   echo "$$ $bs_job $tree $agent" > "$BS_SELFTEST_PIDFILE"
              until [ -e "$BS_SELFTEST_PIDFILE.exit" ]; do sleep 0.2; done ;;
    esac
    wait "$bs_job" 2>/dev/null
    bs_selftest_finish
  fi
  left="$(bs_agent_left "$tree" "$agent")"
  if [ -n "$left" ]; then
    bs_result="${bs_result:-left:$(wc -l <<< "$left")}"
    bs_agent_sweep "$tree" "$agent"
  fi
  bs_result="${bs_result:-nothing-left}"
}
# WHY: the interruption tests below run this script in this mode: the live part's gateway step,
# held until the test signals the script or asks it to exit.
if [ "${BS_SELFTEST:-}" = gateway ]; then
  bs_live_traps
  bs_gateway "$bs_root/gw" "$bs_root/gw.out"
  echo "$$ $!" > "$BS_SELFTEST_PIDFILE"
  until [ -e "$BS_SELFTEST_PIDFILE.exit" ]; do sleep 0.2; done
  exit 0
fi
# WHY: the agent interruption tests run this script in this mode: a sidecar stand-in on its own
# labelled network and the fixture agent in its namespace. The script registers the agent's ID only
# after the test creates PIDFILE.go, so a signal sent before that lands while the agent container
# exists but is not registered.
if [ "${BS_SELFTEST:-}" = agent ]; then
  bs_live_traps
  bs_ltree="${BS_SELFTEST_TREE:-$bs_root/bslive-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')}"; bs_lname="${bs_ltree##*/}"; bs_limage=""
  bs_side="silo-browser-$bs_lname-side"; bs_net="silo-browser-$bs_lname-net"; mkdir -p "$bs_ltree"
  podman network create --label "io.siloai.browser.tree=$bs_ltree" "$bs_net" >/dev/null || exit 2
  podman --default-mounts-file=/dev/null run -d --name "$bs_side" --label "io.siloai.browser.tree=$bs_ltree" \
    --network="$bs_net" --entrypoint sleep "$SILO_TEST_IMAGE" 300 >/dev/null || exit 2
  bs_fixture_agent_start "$bs_ltree" podman --default-mounts-file=/dev/null run --rm --userns=keep-id \
    --security-opt label=disable --network="container:$bs_side" -v "$bs_ltree:$bs_ltree" \
    "$SILO_TEST_IMAGE" bash -c "$bs_agent_script" _ "$bs_ltree/agent-id"
  echo "$$ $bs_ltree" > "$BS_SELFTEST_PIDFILE"
  until [ -e "$BS_SELFTEST_PIDFILE.go" ]; do sleep 0.2; done
  bs_agent="$(bs_fixture_agent_wait "$bs_ltree/agent-id" "$bs_side")"
  [ -z "$bs_agent" ] || BS_AGENTS+=( "$bs_agent" )
  until [ -e "$BS_SELFTEST_PIDFILE.exit" ]; do sleep 0.2; done
  exit 0
fi
# WHY: the suite interruption tests run this script in this mode: the suite's own agent interruption
# step, held in the handshake with its child, until the test signals it.
if [ "${BS_SELFTEST:-}" = outer ]; then
  bs_agent_after none hold
  exit 0
fi

# schema and network policy
bs_bad() {
  local name="$1" body="$2" want="$3" out rc
  bs_tree "$bs_root/schema" "$body"
  out="$(bs_dry "$bs_root/schema/w" "${@:4}" claude)"; rc=$?
  assert_eq "schema: $name exits 2" "2" "$rc"
  assert_contains "schema: $name message" "$out" "$want"
}
bs_bad "browser not a bool" "$bs_base"$'\nbrowser: "yes"' "browser must be true or false"
bs_bad "variant widens browser" "$bs_base"$'\nvariants:\n  b: {browser: true}' "variants.b.browser: true would widen"
bs_tree "$bs_root/schema" "$bs_base"$'\nbrowser: true\nvariants:\n  ci: {harden: true, network: none}\n  gw: {harden: true, network: gateway}\n  nob: {harden: true, network: none, browser: false}\n  tmp: {home: none}\n  tmpnob: {home: none, browser: false}'
out="$(SILOAI_VARIANT=ci bs_dry "$bs_root/schema/w" claude)"; rc=$?
assert_eq       "policy: network none + browser refused" "2" "$rc"
assert_contains "policy: network none message" "$out" "variant 'ci': browser: true needs network: open, not network: none"
assert_absent   "policy: no container network on refusal" "$out" "--network=container:"
out="$(SILOAI_VARIANT=gw SILOAI_GATEWAY_SOCKET="$bs_root/none.sock" bs_dry "$bs_root/schema/w" claude)"
assert_contains "policy: gateway + browser refused" "$out" "browser: true needs network: open"
out="$(SILOAI_VARIANT=nob bs_dry "$bs_root/schema/w" claude)"
assert_contains "policy: browser: false variant keeps --network=none" "$out" "--network=none"
assert_absent   "policy: browser: false variant has no sidecar" "$out" "--network=container:"
out="$(SILOAI_VARIANT=tmp bs_dry "$bs_root/schema/w" claude)"; rc=$?
assert_eq       "policy: home none + browser refused" "2" "$rc"
assert_contains "policy: home none message" "$out" "variant 'tmp': browser: true needs a persistent home; home: none cannot hold the agents' MCP configuration"
out="$(SILOAI_VARIANT=tmpnob bs_dry "$bs_root/schema/w" claude)"
assert_contains "policy: home none with browser: false launches without the sidecar" "$out" "--tmpfs /home/dev"
assert_absent   "policy: home none with browser: false has no sidecar" "$out" "--network=container:"
out="$(SILOAI_RUNTIME=container bs_dry "$bs_root/schema/w" claude)"
assert_contains "policy: Apple container runtime refused" "$out" "docs/docker-and-apple-container.md#apple-container-not-supported-yet"

# resource names: tree-keyed and outside the project image namespace
on_c="$(bs_names "$bs_root/on" bsfix container)"
assert_contains "names: container carries the name and a tree digest" "$on_c" "silo-browser-bsfix-"
assert_eq "names: same name in another tree gets another container" "different" \
  "$([ "$on_c" != "$(bs_names "$bs_root/other" bsfix container)" ] && echo different)"
assert_eq "names: same name in another tree gets another volume" "different" \
  "$([ "$(bs_names "$bs_root/on" bsfix volume)" != "$(bs_names "$bs_root/other" bsfix volume)" ] && echo different)"
assert_contains "names: image under localhost/silo-browser/" "$(bs_names "$bs_root/on" x image)" "localhost/silo-browser/x-"
assert_absent "names: browser image of tree x never equals project image of tree x-browser" \
  "$(bs_names "$bs_root/on" x image)" "silo-x-browser:latest"

# dry run of an enabled tree
bs_tree "$bs_root/on" "$bs_base"$'\nbrowser: true'
out="$(bs_dry "$bs_root/on/w" claude)"
assert_contains "dry: joins the sidecar network namespace" "$out" "--network=container:$on_c"
assert_contains "dry: policy line names the sidecar" "$out" "browser=$on_c"
assert_contains "dry: reports the MCP seeding" "$out" "would add browser MCP server(s) playwright, chrome-devtools to $bs_root/on/.silo-home/.claude.json"
assert          "dry: writes no MCP config" test ! -e "$bs_root/on/.silo-home/.claude.json"
out="$(bs_dry "$bs_root/schema/w" codex)"
assert_contains "dry: codex config seeded too" "$out" "/.codex/config.toml"
bs_tree "$bs_root/off" "$bs_base"
out="$(bs_dry "$bs_root/off/w" claude)"
assert_contains "dry: default policy line browser=off" "$out" "browser=off"
assert_absent   "dry: no sidecar without browser: true" "$out" "--network=container:"

# MCP seeding: merge, never clobber; retry skipped files; reseed a recreated home
sd="$bs_root/seed"; bs_tree "$sd" "$bs_base"$'\nbrowser: true'
mkdir -p "$sd/.silo-home/.pi/agent" "$sd/.silo-home/.codex"
chmod 700 "$sd/.silo-home"
printf '{"userID":"keep","mcpServers":{"playwright":{"type":"http","url":"http://example.invalid/mine"}}}\n' > "$sd/.silo-home/.claude.json"
printf 'model = "o3"\n\n[mcp_servers.other]\ncommand = "other-mcp"\n' > "$sd/.silo-home/.codex/config.toml"
printf 'not json\n' > "$sd/.silo-home/.pi/agent/mcp.json"
bs_prepare() { "$REPO/dist/silo-core" project_home prepare --tree "$sd" --browser true 2>&1; }
out="$(bs_prepare)"
claude_json="$(cat "$sd/.silo-home/.claude.json")"
assert_eq "seed: claude keeps the user's playwright entry" "http://example.invalid/mine" \
  "$(jq -r '.mcpServers.playwright.url' <<< "$claude_json")"
assert_eq "seed: claude keeps other keys" "keep" "$(jq -r .userID <<< "$claude_json")"
assert_eq "seed: claude gains chrome-devtools (stdio, pinned)" "stdio npx -y chrome-devtools-mcp@1.13.0 --browserUrl=http://127.0.0.1:9222" \
  "$(jq -r '.mcpServers["chrome-devtools"] | "\(.type) \(.command) \(.args[0:3] | join(" "))"' <<< "$claude_json")"
assert_eq "seed: invalid pi mcp.json left unchanged" "not json" "$(cat "$sd/.silo-home/.pi/agent/mcp.json")"
assert_contains "seed: invalid pi mcp.json warned" "$out" "is not valid JSON"
codex_toml="$(python3 -c 'import sys,tomllib,json;print(json.dumps(tomllib.load(open(sys.argv[1],"rb"))))' "$sd/.silo-home/.codex/config.toml")"
assert_eq "seed: codex keeps model and other server" "o3 other-mcp" "$(jq -r '"\(.model) \(.mcp_servers.other.command)"' <<< "$codex_toml")"
assert_eq "seed: codex playwright over streamable HTTP" "http://127.0.0.1:8931/mcp" "$(jq -r '.mcp_servers.playwright.url' <<< "$codex_toml")"
assert_eq "seed: codex chrome-devtools startup timeout" "120" "$(jq -r '.mcp_servers["chrome-devtools"].startup_timeout_sec' <<< "$codex_toml")"
assert_eq "seed: codex file store still set" "file" "$(jq -r .cli_auth_credentials_store <<< "$codex_toml")"
assert_eq "seed: state lists only the files that were seeded" '[".claude.json",".codex/config.toml"]' \
  "$(jq -c .files "$sd/.silo/browser-mcp.applied" 2>/dev/null)"
printf '{"mcpServers":{"mine":{"command":"mine-mcp"}}}\n' > "$sd/.silo-home/.pi/agent/mcp.json"
out="$(bs_prepare)"
assert_eq "seed: a repaired pi mcp.json is seeded on the next launch" "mine-mcp http://127.0.0.1:8931/mcp" \
  "$(jq -r '"\(.mcpServers.mine.command) \(.mcpServers.playwright.url)"' "$sd/.silo-home/.pi/agent/mcp.json")"
jq 'del(.mcpServers["chrome-devtools"])' "$sd/.silo-home/.claude.json" > "$sd/c.json" && mv "$sd/c.json" "$sd/.silo-home/.claude.json"
bs_prepare >/dev/null
assert_eq "seed: a removed entry stays removed" "null" "$(jq -r '.mcpServers["chrome-devtools"]' "$sd/.silo-home/.claude.json")"
mv "$sd/.silo-home" "$sd/.silo-home.old"
bs_prepare >/dev/null
assert_eq "seed: a home moved aside and recreated is seeded again" "http stdio" \
  "$(jq -r '"\(.mcpServers.playwright.type) \(.mcpServers["chrome-devtools"].type)"' "$sd/.silo-home/.claude.json" 2>/dev/null)"
assert_eq "seed: the old home is untouched" "null" "$(jq -r '.mcpServers["chrome-devtools"]' "$sd/.silo-home.old/.claude.json")"
pa="$bs_root/pa"; bs_tree "$pa" "$bs_base"$'\nbrowser: true\nhome_mode: per-agent'
"$REPO/dist/silo-core" project_home prepare --tree "$pa" --project-home "$pa/.silo-homes/agent-pi" --browser true >/dev/null 2>&1
assert_eq "seed: per-agent home gets pi entries" "http://127.0.0.1:8931/mcp chrome-devtools-mcp@1.13.0" \
  "$(jq -r '"\(.mcpServers.playwright.url) \(.mcpServers["chrome-devtools"].args[1])"' "$pa/.silo-homes/agent-pi/.pi/agent/mcp.json" 2>/dev/null)"
assert          "seed: per-agent state under .silo/browser-mcp-applied" test -s "$pa/.silo/browser-mcp-applied/agent-pi"
out="$("$REPO/dist/silo-core" project_home prepare --tree "$bs_root/off" --browser false 2>&1)"
assert          "seed: nothing written without browser" test ! -e "$bs_root/off/.silo-home/.pi/agent/mcp.json"

# silo browser init: templates and pins
out="$(bs_silo "$bs_root/on/w" browser init)"
bdir="$bs_root/on/.silo/browser"
assert_contains "init: reports next step" "$out" "add \`browser: true\`"
assert_eq "init: directory 0700" "700" "$(stat -c %a "$bdir" 2>/dev/null)"
assert_eq "init: Containerfile 0600" "600" "$(stat -c %a "$bdir/Containerfile" 2>/dev/null)"
assert    "init: Containerfile is the template" cmp -s "$REPO/templates/browser/Containerfile" "$bdir/Containerfile"
assert          "init: no compose file (not a supported launch path)" test ! -e "$bdir/compose.yaml"
out="$(bs_silo "$bs_root/on/w" browser init)"
assert_contains "init: refuses to overwrite" "$out" "already has Containerfile, entrypoint.sh"
out="$(bs_silo "$bs_root/on/w" browser frob)"
assert_contains "silo browser: usage on unknown op" "$out" "usage: silo browser"
assert_absent "templates: no @latest" "$(cat "$REPO"/templates/browser/*)" "@latest"
assert_contains "templates: Ubuntu pinned by digest" "$(cat "$REPO/templates/browser/Containerfile")" \
  "ubuntu:26.04@sha256:c098726dd9b9733f3e885f8de0ef375206a311b0a317eadc40d347b1115fb944"
assert_contains "templates: playwright pinned" "$(cat "$REPO/templates/browser/Containerfile")" "ARG PLAYWRIGHT_VERSION=1.64.0"
assert_contains "templates: playwright mcp pinned" "$(cat "$REPO/templates/browser/Containerfile")" "ARG PLAYWRIGHT_MCP_VERSION=0.0.85"
# recovery race, deterministic: a fake podman replays "this launch inspected a stopped sidecar, then
# another launch replaced it before this one removed it"; the stale removal must target the old ID only
fk="$bs_root/fake-podman"; mkdir -p "$fk/bin"
on_v="$(bs_names "$bs_root/on" bsfix volume)"; on_n="$(bs_names "$bs_root/on" bsfix network)"
cat > "$fk/bin/podman" <<FAKE
#!/usr/bin/env bash
[ "\${1:-}" = --default-mounts-file=/dev/null ] && shift
case "\$1 \${2:-}" in
  "container inspect")
    n=\$(cat "$fk/inspects" 2>/dev/null || echo 0); echo \$((n+1)) > "$fk/inspects"
    if [ "\$n" = 0 ]; then id=old-id; running=false; else id=new-id; running=true; fi
    printf '[{"Id":"%s","State":{"Running":%s},"Config":{"Hostname":"%s","Labels":{"io.siloai.browser.tree":"%s","io.siloai.browser.launcher":"silo"}},"Image":"img-id","Mounts":[{"Type":"volume","Name":"%s","Destination":"/data"}],"HostConfig":{"ReadonlyRootfs":true,"PortBindings":{},"NetworkMode":"bridge"},"NetworkSettings":{"Networks":{"%s":{"NetworkID":"net-id"}}}}]\n' "\$id" "\$running" "\$id" "$bs_root/on" "$on_v" "$on_n" ;;
  "network inspect") printf '[{"id":"net-id","labels":{"io.siloai.browser.tree":"%s"}}]\n' "$bs_root/on" ;;
  "volume inspect") echo "$bs_root/on" ;;
  "image inspect") echo '["PATH=/usr/bin:/bin"]' ;;
  "run -d") echo "Error: creating container storage: the container name is already in use" >&2; exit 125 ;;
  "rm -f") echo "rm \${@: -1}" >> "$fk/log" ;;
  "exec "*) echo ;;
  *) exit 0 ;;
esac
FAKE
chmod +x "$fk/bin/podman"
out="$(cd "$bs_root/on" && PATH="$fk/bin:$PATH" "$REPO/dist/silo-core" browser up --start . 2>&1)"; rc=$?
assert_eq       "race: recovery after a concurrent replacement succeeds" "0" "$rc"
assert_contains "race: it joins the replacement" "$out" "$on_c running"
assert_eq       "race: the stale removal targets the old container ID, not the name" "rm old-id" "$(cat "$fk/log" 2>/dev/null)"

# spec check, offline: inspect documents as podman reports them; the runtime is stubbed
bs_spec() {
  local mode="$1" networks="$2" env="$3" hostname="${4:-0123456789ab}" net_label="${5:-$bs_root/on}"
  local fixture="$bs_root/spec"
  mkdir -p "$fixture/bin"
  jq -n --arg tree "$bs_root/on" --arg vol "$on_v" --arg net "$on_n" --arg mode "$mode" \
    --argjson networks "${networks//OWN/$on_n}" --argjson env "$env" --arg host "$hostname" \
    '[{Id:"0123456789abcdef",Image:"img-id",State:{Running:true},
      Config:{Labels:{"io.siloai.browser.tree":$tree,"io.siloai.browser.launcher":"silo"},Env:$env,Hostname:$host},
      Mounts:[{Type:"volume",Name:$vol,Destination:"/data"}],
      HostConfig:{ReadonlyRootfs:true,PortBindings:{},NetworkMode:$mode},NetworkSettings:{Networks:$networks}}]' > "$fixture/state"
  jq -n --arg label "$net_label" '[{id:"net-id",labels:{"io.siloai.browser.tree":$label}}]' > "$fixture/net"
  cat > "$fixture/bin/podman" <<'SPEC_RUNTIME'
#!/usr/bin/env bash
case "$1" in --default-mounts-file=*) shift;; esac
case "$1 $2" in
  "container inspect") cat "$BS_SPEC/state" ;;
  "network inspect") cat "$BS_SPEC/net" ;;
  "volume inspect") printf "%s\n" "$BS_TREE" ;;
  "image inspect") echo '["PATH=/usr/bin:/bin","HOME=/data"]' ;;
  "exec "*) : ;;
esac
SPEC_RUNTIME
  chmod +x "$fixture/bin/podman"
  local output
  if output="$(BS_SPEC="$fixture" BS_TREE="$bs_root/on" PATH="$fixture/bin:$PATH" \
    "$REPO/dist/silo-core" browser status --runtime podman --start "$bs_root/on" 2>&1)"; then
    echo accepted
  else
    printf '%s\n' "$output"
  fi
}
bs_env_ok='["PATH=/usr/bin:/bin","HOME=/data","HOSTNAME=0123456789ab"]'
bs_own='{"OWN":{"NetworkID":"net-id"}}'
assert_eq       "spec: silo's own sidecar (tree network, image env) accepted" "accepted" "$(bs_spec bridge "$bs_own" "$bs_env_ok")"
assert_contains "spec: host network refused" "$(bs_spec host '{"host":{}}' "$bs_env_ok")" "network mode host instead of network $on_n"
assert_contains "spec: another container's namespace refused" "$(bs_spec container:abc null "$bs_env_ok")" "network mode container:abc"
assert_contains "spec: rootless pasta refused (not the tree's network)" "$(bs_spec pasta null "$bs_env_ok")" "network mode pasta"
assert_contains "spec: the shared default bridge refused" "$(bs_spec bridge '{"podman":{"NetworkID":"def"}}' "$bs_env_ok")" \
  "networks podman instead of only $on_n owned by this tree"
assert_contains "spec: an extra network refused" \
  "$(bs_spec bridge '{"OWN":{"NetworkID":"net-id"},"shared":{"NetworkID":"s"}}' "$bs_env_ok")" "networks shared $on_n instead of only"
assert_contains "spec: a network of the same name but another ID refused" \
  "$(bs_spec bridge '{"OWN":{"NetworkID":"other-id"}}' "$bs_env_ok")" "instead of only $on_n owned by this tree"
assert_contains "spec: the tree's network name owned by another tree refused" \
  "$(bs_spec bridge "$bs_own" "$bs_env_ok" 0123456789ab /elsewhere)" "network $on_n belongs to /elsewhere"
assert_contains "spec: inherited environment refused" \
  "$(bs_spec bridge "$bs_own" '["PATH=/usr/bin:/bin","HOME=/data","SYNTH_SECRET_105=leak"]')" "environment beyond the image's: SYNTH_SECRET_105"
assert_absent   "spec: the refusal never prints a value" \
  "$(bs_spec bridge "$bs_own" '["PATH=/usr/bin:/bin","SYNTH_SECRET_105=leak"]')" "leak"
assert_contains "spec: a changed image variable refused" "$(bs_spec bridge "$bs_own" '["PATH=/evil:/usr/bin:/bin","HOME=/data"]')" \
  "environment beyond the image's: PATH"
assert_contains "spec: an injected HOSTNAME refused" \
  "$(bs_spec bridge "$bs_own" '["PATH=/usr/bin:/bin","HOME=/data","HOSTNAME=injected"]')" "environment beyond the image's: HOSTNAME"
assert_contains "spec: an overridden hostname refused" \
  "$(bs_spec bridge "$bs_own" '["PATH=/usr/bin:/bin","HOME=/data","HOSTNAME=evil"]' evil)" "hostname set instead of the runtime's default"

# join race, deterministic: a fake podman replaces the sidecar right after the readiness probe of
# the launch's ensure, before the agent starts; the agent must join only the validated container ID
sw="$bs_root/swap"; bs_tree "$sw" "$bs_base"$'\nbrowser: true\nimage: silo-silo:latest'
sw_c="$(bs_names "$sw" bsfix container)"; sw_v="$(bs_names "$sw" bsfix volume)"; sw_n="$(bs_names "$sw" bsfix network)"
sw_old="$(printf '1%.0s' {1..64})"; sw_new="$(printf '2%.0s' {1..64})"
fs="$bs_root/fake-swap"; mkdir -p "$fs/bin"
cat > "$fs/bin/podman" <<FAKE
#!/usr/bin/env bash
[ "\${1:-}" = --default-mounts-file=/dev/null ] && shift
id=\$(cat "$fs/current-id")
case "\$1 \${2:-}" in
  "container inspect")
    if [ "\$3" = --format ]; then [ "\$5" = "$sw_c" ] && echo "\$id"; exit 0; fi
    [ "\$3" = "$sw_c" ] || [ "\$3" = "\$id" ] || exit 1
    printf '[{"Id":"%s","State":{"Running":true},"Config":{"Hostname":"%s","Labels":{"io.siloai.browser.tree":"%s","io.siloai.browser.launcher":"silo"}},"Image":"img-id","Mounts":[{"Type":"volume","Name":"%s","Destination":"/data"}],"HostConfig":{"ReadonlyRootfs":true,"PortBindings":{},"NetworkMode":"bridge"},"NetworkSettings":{"Networks":{"%s":{"NetworkID":"net-id"}}}}]\n' "\$id" "\${id:0:12}" "$sw" "$sw_v" "$sw_n" ;;
  "network inspect") printf '[{"id":"net-id","labels":{"io.siloai.browser.tree":"%s"}}]\n' "$sw" ;;
  "volume inspect") echo "$sw" ;;
  "image inspect") echo '["PATH=/usr/bin:/bin"]' ;;
  "exec "*) echo "exec \$2" >> "$fs/log"; [ ! -e "$fs/swap" ] || echo "$sw_new" > "$fs/current-id"; echo ;;
  "run "*) echo "run \$*" >> "$fs/log" ;;
  *) echo "other \$*" >> "$fs/log" ;;
esac
FAKE
chmod +x "$fs/bin/podman"
echo "$sw_old" > "$fs/current-id"
out="$(PATH="$fs/bin:$PATH" bs_run "$sw/w" bash -c 'echo agent-ran')"; rc=$?
assert_eq       "join: an unchanged sidecar launches the agent" "0" "$rc"
assert_contains "join: the readiness probe targets the validated container ID" "$(cat "$fs/log")" "exec $sw_old"
assert_contains "join: the agent joins the validated container ID" "$(grep '^run ' "$fs/log")" "--network=container:$sw_old"
assert_absent   "join: the agent never joins by the sidecar's name" "$(grep '^run ' "$fs/log")" "--network=container:$sw_c"
: > "$fs/log"; echo "$sw_old" > "$fs/current-id"; : > "$fs/swap"
out="$(PATH="$fs/bin:$PATH" bs_run "$sw/w" bash -c 'echo agent-ran')"; rc=$?
assert_eq       "join: a sidecar replaced between validation and join fails the launch" "2" "$rc"
assert_contains "join: the failure names the replaced sidecar" "$out" "$sw_c is no longer the sidecar container validated for this launch"
assert_absent   "join: no agent container is started" "$(cat "$fs/log")" "run "

# readiness stamp (ticket-136): a launch that finds the container start it probed less than 900 s ago skips only
# the probe; every ownership and spec check still runs, and up/status always probe
st="$bs_root/stamp"; bs_tree "$st" "$bs_base"$'\nbrowser: true\nimage: silo-silo:latest'
st_c="$(bs_names "$st" bsfix container)"; st_v="$(bs_names "$st" bsfix volume)"; st_n="$(bs_names "$st" bsfix network)"
st_id="$(printf '3%.0s' {1..64})"; fst="$bs_root/fake-stamp"; mkdir -p "$fst/bin"
echo 100 > "$fst/pid"; echo "$st" > "$fst/label"
cat > "$fst/bin/podman" <<FAKE
#!/usr/bin/env bash
[ "\${1:-}" = --default-mounts-file=/dev/null ] && shift
case "\$1 \${2:-}" in
  "container inspect")
    if [ "\$3" = --format ]; then echo "$st_id"; exit 0; fi
    printf '[{"Id":"%s","State":{"Running":true,"StartedAt":"2026-11-30T10:00:00Z","Pid":%s},"Config":{"Hostname":"%s","Labels":{"io.siloai.browser.tree":"%s","io.siloai.browser.launcher":"silo"}},"Image":"img-id","Mounts":[{"Type":"volume","Name":"%s","Destination":"/data"}],"HostConfig":{"ReadonlyRootfs":true,"PortBindings":{},"NetworkMode":"bridge"},"NetworkSettings":{"Networks":{"%s":{"NetworkID":"net-id"}}}}]\n' "$st_id" "\$(cat "$fst/pid")" "${st_id:0:12}" "\$(cat "$fst/label")" "$st_v" "$st_n" ;;
  "network inspect") echo "net \$*" >> "$fst/log"; printf '[{"id":"net-id","labels":{"io.siloai.browser.tree":"%s"}}]\n' "$st" ;;
  "volume inspect") echo "vol \$*" >> "$fst/log"; echo "$st" ;;
  "image inspect") echo "img \$*" >> "$fst/log"; echo '["PATH=/usr/bin:/bin"]' ;;
  "exec "*) echo "exec \$2" >> "$fst/log"; echo ;;
  "run "*) echo "run \$*" >> "$fst/log" ;;
  *) ;;
esac
FAKE
chmod +x "$fst/bin/podman"
st_launch() { : > "$fst/log"; PATH="$fst/bin:$PATH" bs_run "$st/w" bash -c 'echo agent-ran'; }
st_probes() { grep -c '^exec ' "$fst/log"; }
st_launch >/dev/null; rc=$?
assert_eq       "stamp: first launch exits 0" "0" "$rc"
assert_eq       "stamp: first launch probes" "1" "$(st_probes)"
assert_eq       "stamp: written 0600 in .silo" "600" "$(stat -c %a "$st/.silo/browser-ready.json" 2>/dev/null)"
st_launch >/dev/null; rc=$?
assert_eq       "stamp: second launch exits 0" "0" "$rc"
assert_eq       "stamp: second launch skips the probe" "0" "$(st_probes)"
assert_contains "stamp: the spec inspects still run" "$(cat "$fst/log")" "net network inspect"
assert_contains "stamp: the volume ownership check still runs" "$(cat "$fst/log")" "vol volume inspect"
assert_contains "stamp: the agent joins the validated ID" "$(grep '^run ' "$fst/log")" "--network=container:$st_id"
echo 101 > "$fst/pid"; st_launch >/dev/null
assert_eq       "stamp: a new Pid (restarted container) probes" "1" "$(st_probes)"
python3 - "$st/.silo/browser-ready.json" <<'PY3'
import json, os, sys
path = sys.argv[1]; stamp = json.load(open(path)); stamp["time"] -= 901
fd = os.open(path + ".new", os.O_WRONLY | os.O_CREAT, 0o600); os.write(fd, json.dumps(stamp).encode()); os.close(fd)
os.replace(path + ".new", path)
PY3
st_launch >/dev/null
assert_eq       "stamp: older than 900 s probes" "1" "$(st_probes)"
chmod 644 "$st/.silo/browser-ready.json"; st_launch >/dev/null
assert_eq       "stamp: a group/world-readable stamp is ignored" "1" "$(st_probes)"
printf 'garbage' > "$st/.silo/browser-ready.json"; chmod 600 "$st/.silo/browser-ready.json"; st_launch >/dev/null
assert_eq       "stamp: a garbage stamp probes" "1" "$(st_probes)"
st_launch >/dev/null; echo "/elsewhere" > "$fst/label"
out="$(st_launch)"; rc=$?
assert_eq       "stamp: a foreign sidecar is refused despite a valid stamp" "2" "$rc"
assert_contains "stamp: refusal names the owner" "$out" "belongs to /elsewhere"
assert_absent   "stamp: no agent started for a foreign sidecar" "$(cat "$fst/log")" "run "
echo "$st" > "$fst/label"; st_launch >/dev/null; : > "$fst/log"
(cd "$st" && PATH="$fst/bin:$PATH" "$REPO/dist/silo-core" browser status >/dev/null 2>&1)
assert_eq       "stamp: silo browser status always probes" "1" "$(st_probes)"
: > "$fst/log"; (cd "$st" && PATH="$fst/bin:$PATH" "$REPO/dist/silo-core" browser up >/dev/null 2>&1)
assert_eq       "stamp: silo browser up always probes" "1" "$(st_probes)"
(cd "$st" && PATH="$fst/bin:$PATH" "$REPO/dist/silo-core" browser down >/dev/null 2>&1)
assert          "stamp: silo browser down removes it" test ! -e "$st/.silo/browser-ready.json"

# the production readiness probe against fake endpoints: only a well-formed JSON-RPC initialize result is ready
if have_cmd node; then
  for bs_mode in ok-json ok-sse error-mentions-serverInfo error-and-result result-without-serverInfo wrong-id \
                 sse-two-data not-json http-500 no-session-id delete-500 cdp-no-ws; do
    bs_fifo="$bs_root/probe-fifo"; rm -f "$bs_fifo"; mkfifo "$bs_fifo"
    node "$REPO/test/fixtures/fake-sidecar.mjs" "$bs_mode" > "$bs_fifo" & bs_pid=$!
    read -r bs_cp bs_mp < "$bs_fifo"; rm -f "$bs_fifo"
    bs_src="$(sed '1,/^const browserProbe = `$/d; /^`$/,$d' "$REPO/core/browser_probe.go" |
      sed -e "s@:9222/@:$bs_cp/@g" -e "s@:8931/@:$bs_mp/@g")"
    bs_verdict="$(node --input-type=module -e "$bs_src" 2>&1)"; bs_verdict="${bs_verdict:-ready}"
    kill "$bs_pid" 2>/dev/null; wait "$bs_pid" 2>/dev/null
    case "$bs_mode" in
      ok-json|ok-sse|no-session-id|delete-500) bs_want=ready ;;
      cdp-no-ws) bs_want=cdp ;;
      *) bs_want=playwright-mcp ;;
    esac
    assert_eq "probe: $bs_mode" "$bs_want" "$bs_verdict"
  done
else
  skip "probe fixtures" "node not installed"
fi

# inherited launch variables: names run.sh and the data policy assign only on some branches, exported
# by the launching shell, change nothing when the browser feature is off
bs_inherited=( browser_id="$sw_old" DATA_BROWSER=silo-browser-inherited DATA_NETWORK=none DATA_HARDEN=true
               DATA_GATEWAY_SOCKET="$bs_root/inherited.sock" )
fo="$bs_root/fake-off"; mkdir -p "$fo/bin" "$bs_root/legacy"
cat > "$fo/bin/podman" <<FAKE
#!/usr/bin/env bash
[ "\${1:-}" = --default-mounts-file=/dev/null ] && shift
case "\$1" in run) echo "run \$*" >> "$fo/log" ;; esac
FAKE
chmod +x "$fo/bin/podman"
bs_with() { (if [ "$1" = inherited ]; then export "${bs_inherited[@]}"; fi; shift; "$@"); }
bs_off_launch() { : > "$fo/log"; out="$(PATH="$fo/bin:$PATH" bs_run "$bs_root/off/w" bash -c true)"; echo "rc=$? $out"; cat "$fo/log"; }
for bs_case in "project dry run|bs_dry $bs_root/off/w claude" "project launch|bs_off_launch" \
               "legacy dry run|bs_dry $bs_root/legacy claude"; do
  read -r -a bs_cmd <<< "${bs_case#*|}"
  bs_want="$(SILOAI_RUNTIME=podman bs_with clean "${bs_cmd[@]}")"
  assert_contains "inherited: control: ${bs_case%%|*} starts the agent" "$bs_want" "run --rm"
  assert_eq "inherited: ${bs_case%%|*} with the browser off is unchanged" "$bs_want" \
    "$(SILOAI_RUNTIME=podman bs_with inherited "${bs_cmd[@]}")"
done

# teardown, deterministic: another container shares the sidecar's namespace and is listed first; only
# the agent that reported its own ID is removed
fa="$bs_root/fake-agents"; mkdir -p "$fa/bin"
fa_own="$(printf 'a%.0s' {1..64})"; fa_other="$(printf 'f%.0s' {1..64})"; fa_sid="$(printf '5%.0s' {1..64})"
cat > "$fa/bin/podman" <<FAKE
#!/usr/bin/env bash
case "\$*" in
  "container inspect --format {{.Id}} sidecar") echo "$fa_sid" ;;
  "container inspect --format {{.HostConfig.NetworkMode}} "*|"inspect "*" --format {{.HostConfig.NetworkMode}}") echo "container:$fa_sid" ;;
  "ps -q --no-trunc") printf '%s\n' "$fa_other" "$fa_own" ;;
  "rm -f -t 0 "*) echo "rm \${@: -1}" >> "$fa/log" ;;
esac
FAKE
chmod +x "$fa/bin/podman"
bs_teardown_with() {
  echo "$1" > "$fa/agent-id"; : > "$fa/log"
  (PATH="$fa/bin:$PATH"; bs_ltree="$bs_root/fixture-tree"; bs_lname=fixture; bs_limage="fixture-image"
   agent="$(bs_fixture_agent "$fa/agent-id" sidecar)"; [ -z "$agent" ] || BS_AGENTS+=( "$agent" ); bs_live_cleanup)
  cat "$fa/log"
}
assert_eq "teardown: removes the agent by the ID it reported, not the first container in the namespace" \
  "rm $fa_own" "$(bs_teardown_with "$fa_own")"
assert_eq "teardown: removes no agent without a reported ID" "" "$(bs_teardown_with "")"

# interruption: the gateway step of this script, signalled like Ctrl-C (SIGINT to the process group)
# or a supervisor (SIGTERM to the script), or left to exit normally, leaves no helper process
bs_helper_after() {
  local pidfile="$bs_root/selftest-$1-$2.pid" job script helper n=0
  BS_SELFTEST=gateway BS_SELFTEST_PIDFILE="$pidfile" setsid env --default-signal=INT,TERM bash "$bs_self" >/dev/null 2>&1 &
  job=$!
  while [ ! -s "$pidfile" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n+1)); done
  read -r script helper < "$pidfile" 2>/dev/null || { echo "selftest-not-started"; return; }
  kill -0 "$helper" 2>/dev/null || { echo "helper-not-started"; return; }
  case "$2" in
    group)  kill "-$1" -- "-$script" ;;
    script) kill "-$1" "$script" ;;
    exit)   : > "$pidfile.exit" ;;
  esac
  wait "$job" 2>/dev/null
  n=0; while kill -0 "$script" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n+1)); done
  if kill -0 "$helper" 2>/dev/null; then
    echo "helper-left"
    grep -qa network_fixture "/proc/$helper/cmdline" 2>/dev/null && kill "$helper"
  else
    echo "helper-reaped"
  fi
}
assert_eq "teardown: Ctrl-C (SIGINT to the process group) reaps the gateway helper" "helper-reaped" "$(bs_helper_after INT group)"
assert_eq "teardown: SIGTERM to the script reaps the gateway helper" "helper-reaped" "$(bs_helper_after TERM script)"
assert_eq "teardown: a normal exit reaps the gateway helper" "helper-reaped" "$(bs_helper_after none exit)"

# live: sidecar + both MCP paths from inside the agent container
# WARN: the live part keeps the real HOME: rootless podman keeps its image storage under it.
bs_lrun()  { local dir="$1"; shift; (cd "$dir" && env -u SILOAI_DATA_PROFILE "$REPO/run.sh" "$@" </dev/null 2>&1); }
bs_lsilo() { local dir="$1"; shift; (cd "$dir" && env -u SILOAI_DATA_PROFILE "$REPO/silo" "$@" 2>&1); }
bs_proxy_env=( HTTPS_PROXY=http://u:synth-proxy-secret-095@127.0.0.1:9 https_proxy=http://u:synth-proxy-secret-095@127.0.0.1:9
               HTTP_PROXY=http://u:synth-proxy-secret-095@127.0.0.1:9 http_proxy=http://u:synth-proxy-secret-095@127.0.0.1:9 )
bs_live() {
  local img="${SILO_TEST_IMAGE:-silo-silo:latest}" name tree c vol bimg out
  name="bslive-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  tree="$bs_root/$name"; bs_ltree="$tree"; bs_lname="$name"
  bs_tree "$tree" "$(printf 'version: 1\nworkspace: cwd\nname: %s\nbrowser: true\nimage: %s' "$name" "$img")"
  c="$(bs_names "$tree" "$name" container)"; vol="$(bs_names "$tree" "$name" volume)"; bimg="$(bs_names "$tree" "$name" image)"; bs_limage="$bimg"
  local net; net="$(bs_names "$tree" "$name" network)"
  if podman container exists "$c" || podman volume exists "$vol" || podman image exists "$bimg" \
     || podman network exists "$net"; then
    skip "browser sidecar live checks" "resources named $c already exist; not touching them"; return
  fi
  bs_live_traps
  local networks_before; networks_before="$(bs_networks)"
  bs_lsilo "$tree/w" browser init >/dev/null

  # a volume of the same name owned by another tree is neither used nor removed
  podman volume create --label "io.siloai.browser.tree=$tree.foreign" "$vol" >/dev/null
  out="$(bs_lsilo "$tree/w" browser up)"
  assert_contains "live: up refuses another tree's volume" "$out" "volume $vol belongs to $tree.foreign"
  out="$(bs_lsilo "$tree/w" browser down --volume)"
  assert_contains "live: down --volume refuses another tree's volume" "$out" "belongs to $tree.foreign"
  assert "live: the foreign volume survives" podman volume exists "$vol"
  bs_rm_owned volume "$vol" "$tree.foreign"
  # the same for a network of the tree's network name
  podman network create --label "io.siloai.browser.tree=$tree.foreign" "$net" >/dev/null
  out="$(bs_lsilo "$tree/w" browser up)"
  assert_contains "live: up refuses another tree's network" "$out" "network $net belongs to $tree.foreign"
  out="$(bs_lsilo "$tree/w" browser down)"
  assert_contains "live: down refuses another tree's network" "$out" "network $net belongs to $tree.foreign"
  assert "live: the foreign network survives" podman network exists "$net"
  bs_rm_owned network "$net" "$tree.foreign"

  out="$(bs_lsilo "$tree/w" browser up)"
  assert_contains "live: up refuses before build" "$out" "run: silo browser build"
  if ! out="$(bs_lsilo "$tree/w" browser build 2>&1)"; then fail "live: silo browser build" "$(tail -5 <<< "$out")"; return; fi
  ok "live: silo browser build"
  local bs_ienv=(); mapfile -t bs_ienv < <(podman image inspect --format '{{range .Config.Env}}--env={{.}}{{"\n"}}{{end}}' "$bimg" | grep .)
  # bs_fixture VOLUME [run flags] -- [command]: a container with the sidecar's name, labels and the
  # isolation flags silo uses, so a test changes exactly one property
  bs_fixture() {
    local volume="$1" flags=() network="--network=$net"; shift
    while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
      case "$1" in --network=*) network="$1" ;; *) flags+=( "$1" ) ;; esac; shift
    done; shift
    podman network exists "$net" || podman network create --label "io.siloai.browser.tree=$tree" "$net" >/dev/null
    podman --default-mounts-file=/dev/null run -d --name "$c" --label "io.siloai.browser.tree=$tree" \
      --label io.siloai.browser.launcher=silo --http-proxy=false --env-host=false --unsetenv-all "${bs_ienv[@]}" \
      "$network" --read-only -v "$volume:/data" ${flags[@]+"${flags[@]}"} "$bimg" "$@" >/dev/null
  }

  # readiness: a running container whose endpoints answer with HTTP errors / no browser is not ready
  podman volume create --label "io.siloai.browser.tree=$tree" "$vol" >/dev/null
  bs_fixture "$vol" --entrypoint node -- -e '
    const h = require("http");
    h.createServer((q, s) => { s.writeHead(200, {"content-type": "application/json"}); s.end("{}"); }).listen(9222, "127.0.0.1");
    h.createServer((q, s) => { s.writeHead(500); s.end("nope"); }).listen(8931, "127.0.0.1");'
  sleep 1
  out="$(SILOAI_BROWSER_READY_TIMEOUT=4 bs_lsilo "$tree/w" browser up)"; rc=$?
  assert_eq       "live: up on a running but broken sidecar fails" "2" "$rc"
  assert_contains "live: up names both broken endpoints" "$out" "is not ready (cdp, playwright-mcp not answering correctly)"
  out="$(bs_lsilo "$tree/w" browser status)"; rc=$?
  assert_eq       "live: status of the broken sidecar exits 1" "1" "$rc"
  assert_contains "live: status reports playwright-mcp down" "$out" "playwright-mcp: http://127.0.0.1:8931/mcp down"
  bs_rm_owned container "$c" "$tree"

  # A synthetic rootless mounts.conf entry (read from $HOME) would be injected into every podman container.
  local mc="$bs_root/mc-home"; mkdir -p "$mc/.config/containers" "$mc/secret"
  echo synth-mount-secret-095 > "$mc/secret/token"
  echo "$mc/secret:/run/synth-secrets" > "$mc/.config/containers/mounts.conf"
  local mc_env=( HOME="$mc" XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}" XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}" )
  assert_eq "live: control: podman injects the synthetic mounts.conf credential by default" "synth-mount-secret-095" \
    "$(env "${mc_env[@]}" podman run --rm --entrypoint cat "$bimg" /run/synth-secrets/token 2>&1)"
  # A test-only containers.conf override (the user's own config is never touched) that would put
  # containers on the host network and copy the launcher's environment, including a synthetic secret.
  local cc="$bs_root/hostile-containers.conf" host_ns side_ns
  printf '[containers]\nnetns = "host"\nenv_host = true\nenv = ["SYNTH_CONF_105=synth-conf-secret-105"]\n' > "$cc"
  local cc_env=( CONTAINERS_CONF_OVERRIDE="$cc" SYNTH_SECRET_105=synth-env-secret-105 )
  host_ns="$(readlink /proc/self/ns/net)"
  assert_eq "live: control: the override puts a plain container on the host network" "$host_ns" \
    "$(env "${cc_env[@]}" podman run --rm --entrypoint readlink "$bimg" /proc/self/ns/net 2>&1)"
  assert_contains "live: control: the override copies the launcher environment" \
    "$(env "${cc_env[@]}" podman run --rm --entrypoint env "$bimg" 2>&1)" "SYNTH_SECRET_105=synth-env-secret-105"
  out="$(cd "$tree/w" && env -u SILOAI_DATA_PROFILE "${bs_proxy_env[@]}" "${mc_env[@]}" "${cc_env[@]}" "$REPO/silo" browser up 2>&1)"
  assert_contains "live: silo browser up" "$out" "$c started"
  side_ns="$(podman exec "$c" readlink /proc/self/ns/net 2>&1)"
  assert_contains "live: sidecar has a network namespace" "$side_ns" "net:["
  assert_eq "live: sidecar netns is private despite netns=host" "private" "$([ "$side_ns" != "$host_ns" ] && echo private)"
  assert_eq "live: sidecar NetworkMode is not host" "private" \
    "$(podman inspect "$c" --format '{{.HostConfig.NetworkMode}}' | grep -vx host >/dev/null && echo private)"
  assert_absent "live: synthetic launcher secret not in the sidecar config" "$(podman inspect "$c" --format '{{json .Config.Env}}')" "SYNTH_"
  assert_absent "live: synthetic launcher secret not in the sidecar processes" "$(podman exec "$c" env)" "SYNTH_"
  assert_absent "live: sidecar init process has no synthetic secret" "$(podman exec "$c" sh -c 'tr "\0" "\n" < /proc/1/environ')" "SYNTH_"
  assert_eq "live: mounts.conf credential not in the sidecar" "absent" \
    "$(podman exec "$c" sh -c 'test -e /run/synth-secrets && echo present || echo absent')"
  assert_absent "live: mounts.conf credential content not readable in the sidecar" \
    "$(podman exec "$c" sh -c 'grep -rs synth-mount-secret /run /data /etc 2>/dev/null; true')" "synth-mount-secret-095"
  assert_absent "live: host proxy credential not in the sidecar config" "$(podman inspect "$c" --format '{{json .Config.Env}}')" "synth-proxy-secret"
  assert_absent "live: host proxy credential not in the sidecar processes" "$(podman exec "$c" env)" "synth-proxy-secret"
  out="$(bs_lsilo "$tree/w" browser up)"
  assert_contains "live: up on a ready sidecar reports running" "$out" "$c running"
  out="$(bs_lsilo "$tree/w" browser status)"
  assert_contains "live: status playwright ok" "$out" "playwright-mcp: http://127.0.0.1:8931/mcp ok"
  assert_contains "live: status cdp ok" "$out" "cdp: http://127.0.0.1:9222 ok"
  assert_eq "live: volume labelled with the tree" "$tree" "$(podman volume inspect --format '{{index .Labels "io.siloai.browser.tree"}}' "$vol")"
  local mounts ports
  mounts="$(podman inspect "$c" --format '{{range .Mounts}}{{.Type}}:{{.Destination}} {{end}}')"
  assert_eq "live: sidecar mounts only its data volume" "volume:/data " "$mounts"
  ports="$(podman inspect "$c" --format '{{json .HostConfig.PortBindings}} {{json .NetworkSettings.Ports}}')"
  assert_eq "live: sidecar publishes no ports" "{} {}" "$ports"
  assert_eq "live: sidecar read-only with no capabilities" "true []" \
    "$(podman inspect "$c" --format '{{.HostConfig.ReadonlyRootfs}} {{.EffectiveCaps}}')"
  assert_absent "live: no podman socket in sidecar" "$(podman inspect "$c" --format '{{json .Mounts}}')" "podman.sock"
  cp "$REPO/test/fixtures/mcp-browser-probe.mjs" "$tree/w/probe.mjs"
  printf '<!doctype html><title>silo-browser-marker-095</title><h1>silo-browser-marker-095</h1>\n' > "$tree/w/index.html"
  # The page is served from the agent container's loopback: the sidecar shares its network namespace.
  out="$(bs_lrun "$tree/w" bash -c 'cd "$1" && (python3 -m http.server 18095 --bind 127.0.0.1 >/dev/null 2>&1 &) && sleep 1 &&
    for s in playwright chrome-devtools; do node probe.mjs ~/.pi/agent/mcp.json "$s" http://127.0.0.1:18095/index.html silo-browser-marker-095 || echo "probe-failed $s"; done
    echo "== pi mcp list"; timeout 180 pi mcp list 2>&1 | sed -n "1,20p"
    echo "== codex mcp list"; codex mcp list 2>&1 | sed -n "1,8p"
    echo "== claude mcp list"; timeout 180 claude mcp list 2>&1 | sed -n "1,8p"' _ "$tree/w")"
  printf '%s\n' "$out" | sed 's/^/    | /'
  assert_contains "live: playwright MCP over HTTP navigate+screenshot" "$out" \
    '{"server":"playwright","transport":"http"'
  assert_contains "live: chrome-devtools MCP over stdio navigate+screenshot" "$out" \
    '{"server":"chrome-devtools","transport":"stdio"'
  assert_absent   "live: no probe failed" "$out" "probe-failed"
  assert_contains "live: pi sees playwright tools" "$out" "playwright: connected"
  assert_contains "live: codex lists the seeded servers" "$out" "chrome-devtools"
  assert_contains "live: claude connects to playwright" "$out" "playwright: http://127.0.0.1:8931/mcp (HTTP) - ✔ Connected"
  assert_contains "live: claude connects to chrome-devtools" "$out" "--no-performance-crux - ✔ Connected"

  # the agent container under the same hostile containers.conf: the sidecar's namespace, not the
  # host's, and none of the launcher's environment
  out="$(cd "$tree/w" && env -u SILOAI_DATA_PROFILE "${cc_env[@]}" "$REPO/run.sh" bash -c 'readlink /proc/self/ns/net; env' </dev/null 2>&1)"
  assert_eq "live: agent joins the sidecar netns under netns=host" "$side_ns" "$(grep -m1 "^net:\[" <<< "$out")"
  assert_absent "live: synthetic launcher secret not in the agent" "$out" "SYNTH_SECRET_105"
  local off="$bs_root/$name-off"
  bs_tree "$off" "$(printf 'version: 1\nworkspace: cwd\nname: %s\nimage: %s' "$name" "$img")"
  out="$(cd "$off/w" && env -u SILOAI_DATA_PROFILE "${cc_env[@]}" "$REPO/run.sh" bash -c 'readlink /proc/self/ns/net; env' </dev/null 2>&1)"
  assert_contains "live: agent without the sidecar has a network namespace" "$(grep -m1 "^net:\[" <<< "$out")" "net:["
  assert_eq "live: agent without the sidecar keeps a private netns under netns=host" "private" \
    "$([ "$(grep -m1 "^net:\[" <<< "$out")" != "$host_ns" ] && echo private)"
  assert_absent "live: synthetic launcher secret not in the agent without the sidecar" "$out" "SYNTH_SECRET_105"
  out="$(cd "$off/w" && env -u SILOAI_DATA_PROFILE HTTPS_PROXY=http://127.0.0.1:9 "$REPO/run.sh" bash -c 'env' </dev/null 2>&1)"
  assert_contains "live: a proxy exported on purpose still reaches the project agent" "$out" "HTTPS_PROXY=http://127.0.0.1:9"
  # network: gateway under the same hostile containers.conf: only the gateway socket, no interfaces but lo
  bs_tree "$off" "$(printf 'version: 1\nworkspace: cwd\nname: %s\nimage: %s\nvariants:\n  gw: {home: isolated, harden: true, network: gateway}' "$name" "$img")"
  local gw="$bs_root/gw"
  bs_gateway "$gw" "$bs_root/gw.out"
  out="$(cd "$off/w" && env -u SILOAI_DATA_PROFILE "${cc_env[@]}" SILOAI_VARIANT=gw SILOAI_GATEWAY_SOCKET="$gw/service.sock" \
    "$REPO/run.sh" python3 -c "$(cat "$REPO/test/fixtures/egress_probe.py")" gateway 9 container </dev/null 2>&1)"
  bs_reap_helpers
  assert_contains "live: gateway mode still routes only through the gateway under the hostile config" "$out" "EGRESS_PASS"

  # a container with the sidecar's name and labels but another volume (e.g. from a hand-written compose
  # file) is refused, not joined
  bs_lsilo "$tree/w" browser down >/dev/null
  podman volume create --label "io.siloai.browser.tree=$tree.foreign" "$vol-other" >/dev/null
  bs_fixture "$vol-other" --
  out="$(bs_lsilo "$tree/w" browser up)"; rc=$?
  assert_eq       "live: up refuses a sidecar with another volume" "2" "$rc"
  assert_contains "live: up names the mismatch" "$out" "does not match the sidecar silo starts (mounts"
  out="$(bs_lrun "$tree/w" bash -c true)"
  assert_contains "live: an agent launch refuses it too" "$out" "does not match the sidecar silo starts"
  out="$(bs_lsilo "$tree/w" browser status)"; rc=$?
  assert_eq       "live: status of a mismatched sidecar exits 1" "1" "$rc"
  bs_rm_owned container "$c" "$tree"; bs_rm_owned volume "$vol-other" "$tree.foreign"

  # a sidecar on the host network or with environment silo did not set is refused, not joined
  bs_fixture "$vol" --network=host --entrypoint sleep -- 300
  out="$(SILOAI_BROWSER_READY_TIMEOUT=4 bs_lsilo "$tree/w" browser up)"; rc=$?
  assert_eq       "live: up refuses a host-network sidecar" "2" "$rc"
  assert_contains "live: up names the host network" "$out" "does not match the sidecar silo starts (network mode host instead of network $net"
  out="$(SILOAI_BROWSER_READY_TIMEOUT=4 bs_lrun "$tree/w" bash -c 'echo agent-ran')"
  assert_absent   "live: an agent launch never joins a host-network sidecar" "$out" "agent-ran"
  bs_rm_owned container "$c" "$tree"
  for spec in "--network=podman|networks podman instead of only $net owned by this tree" \
              "--hostname=evil-105|hostname set instead of the runtime's default" \
              "-e HOSTNAME=injected-105|environment beyond the image's: HOSTNAME"; do
    read -r -a flags <<< "${spec%%|*}"
    bs_fixture "$vol" "${flags[@]}" --entrypoint sleep -- 300
    out="$(SILOAI_BROWSER_READY_TIMEOUT=4 bs_lsilo "$tree/w" browser up)"; rc=$?
    assert_eq       "live: up refuses a sidecar with ${spec%%|*}" "2" "$rc"
    assert_contains "live: up names it (${spec%%|*})" "$out" "${spec#*|}"
    bs_rm_owned container "$c" "$tree"
  done
  bs_fixture "$vol" -e SYNTH_SECRET_105=synth-env-secret-105 --entrypoint sleep -- 300
  out="$(SILOAI_BROWSER_READY_TIMEOUT=4 bs_lsilo "$tree/w" browser up)"; rc=$?
  assert_eq       "live: up refuses a sidecar with extra environment" "2" "$rc"
  assert_contains "live: up names the extra variable" "$out" "environment beyond the image's: SYNTH_SECRET_105"
  assert_absent   "live: the refusal does not print the value" "$out" "synth-env-secret-105"
  bs_rm_owned container "$c" "$tree"

  # two launches recovering a stopped sidecar both succeed and leave one healthy sidecar
  local round ok_rounds=0 a b
  bs_lsilo "$tree/w" browser up >/dev/null
  for round in 1 2 3; do
    podman stop -t 5 "$c" >/dev/null 2>&1
    (bs_lsilo "$tree/w" browser up > "$bs_root/race-a" 2>&1; echo "rc=$?" >> "$bs_root/race-a") &
    (bs_lsilo "$tree/w" browser up > "$bs_root/race-b" 2>&1; echo "rc=$?" >> "$bs_root/race-b") &
    wait
    a="$(cat "$bs_root/race-a")"; b="$(cat "$bs_root/race-b")"
    if [[ "$a" == *"rc=0"* && "$b" == *"rc=0"* ]] && bs_lsilo "$tree/w" browser status >/dev/null \
       && [ "$(podman ps -a -q --filter "name=^$c\$" | wc -l)" = 1 ]; then
      ok_rounds=$((ok_rounds+1))
    else
      printf '    | round %s:\n%s\n%s\n' "$round" "$a" "$b"
    fi
  done
  assert_eq "live: concurrent recovery of a stopped sidecar (3 rounds)" "3" "$ok_rounds"

  # a sidecar replaced after the launch validated it (here: by a host-network container of the same
  # name, created when run.sh resolves the name right before the agent starts) is not joined
  local real sid swap="$bs_root/swap-podman"; real="$(command -v podman)"; mkdir -p "$swap"
  bs_lsilo "$tree/w" browser up >/dev/null
  sid="$(podman container inspect --format '{{.Id}}' "$c")"
  cat > "$swap/podman" <<SWAP
#!/usr/bin/env bash
if [ "\$*" = "container inspect --format {{.Id}} $c" ] && [ ! -e "$swap/swapped" ]; then
  : > "$swap/swapped"
  "$real" rm -f -t 0 "$sid" >/dev/null 2>&1
  "$real" --default-mounts-file=/dev/null run -d --name "$c" --label "io.siloai.browser.tree=$tree" \\
    --network=host --entrypoint sleep "$bimg" 300 >/dev/null
fi
exec "$real" "\$@"
SWAP
  chmod +x "$swap/podman"
  out="$(PATH="$swap:$PATH" bs_lrun "$tree/w" bash -c 'echo agent-ran')"; rc=$?
  assert          "live: the sidecar was replaced between validation and join" test -e "$swap/swapped"
  assert_eq       "live: the launch fails on a sidecar replaced after validation" "2" "$rc"
  assert_contains "live: the failure names the replaced sidecar" "$out" "$c is no longer the sidecar container validated for this launch"
  assert_absent   "live: the agent never ran" "$out" "agent-ran"
  bs_rm_owned container "$c" "$tree"

  bs_lsilo "$tree/w" browser up >/dev/null
  bs_fixture_agent_start "$tree/w" env -u SILOAI_DATA_PROFILE "$REPO/run.sh" bash -c "$bs_agent_script" _ "$tree/w/agent-id"
  local agent; agent="$(bs_fixture_agent_wait "$tree/w/agent-id" "$c")"
  assert "live: the fixture agent reported its own container ID" test -n "$agent"
  [ -z "$agent" ] || BS_AGENTS+=( "$agent" )
  out="$(bs_lsilo "$tree/w" browser down)"
  assert_contains "live: down refuses while an agent shares the network" "$out" "is still used by agent containers"
  [ -z "$agent" ] || podman rm -f -t 0 "$agent" >/dev/null 2>&1
  bs_reap_agents
  out="$(bs_lsilo "$tree/w" browser down --volume)"
  assert_contains "live: down removes the container" "$out" "removed $c"
  assert_contains "live: down --volume removes the volume" "$out" "removed volume $vol"
  assert_contains "live: down removes the tree's network" "$out" "removed network $net"
  assert "live: no sidecar left" bash -c "! podman container exists $c && ! podman volume exists $vol && ! podman network exists $net"
  bs_live_cleanup
  assert "live: cleanup removed the fixture image" bash -c "! podman image exists $bimg"
  assert_eq "live: no network left behind" "$networks_before" "$(bs_networks)"
  assert_eq "live: no network of this fixture left behind" "" \
    "$(podman network ls --format '{{.Name}}' 2>/dev/null | grep -F "silo-browser-$name-")"
  trap t_cleanup EXIT
  trap - INT TERM
}
# interruption of the suite, live: this script held in its agent interruption step, with the child in
# the .go/.exit handshake, then signalled like Ctrl-C (SIGINT to its process group) or a supervisor
# (SIGTERM to it), leaves no fixture container, network or process of the child's run
bs_outer_after() {
  local pidfile="$bs_root/outer-$1-$2.pid" outer inner tree agent n=0 left
  bs_result=""
  bs_selftest_start BS_SELFTEST=outer BS_SELFTEST_PIDFILE="$pidfile" SILO_TEST_IMAGE="${SILO_TEST_IMAGE:-silo-silo:latest}"
  while [ ! -s "$pidfile" ] && [ "$n" -lt 1000 ]; do sleep 0.1; n=$((n+1)); done
  if ! read -r outer inner tree agent < "$pidfile" 2>/dev/null; then bs_result="outer-not-started"; bs_selftest_finish; return; fi
  if [ -n "$agent" ]; then
    case "$2" in
      group)  kill "-$1" -- "-$outer" ;;
      script) kill "-$1" "$outer" ;;
    esac
  else
    bs_result="agent-not-started"
  fi
  wait "$bs_job" 2>/dev/null
  bs_selftest_finish
  left="$( { bs_agent_left "$tree" "$agent"; pgrep -f -- "$tree"
             ! kill -0 "$inner" 2>/dev/null || echo "child $inner"; } | grep . | sort -u)"
  if [ -n "$left" ]; then
    bs_result="${bs_result:-left:$(wc -l <<< "$left")}"
    # WHY: a child left by the old harness waits for the handshake forever; TERM runs its own cleanup.
    if tr '\0' ' ' < "/proc/$inner/cmdline" 2>/dev/null | grep -F "$bs_self" >/dev/null; then
      kill -TERM "$inner" 2>/dev/null
      n=0; while kill -0 "$inner" 2>/dev/null && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n+1)); done
    fi
    bs_agent_sweep "$tree" "$agent"
  fi
  bs_result="${bs_result:-nothing-left}"
}
# interruption of the suite, live: SIGTERM to this script between starting its agent step's child and
# registering it leaves no process, container or network of the child's run
bs_startup_after() {
  local pidfile="$bs_root/startup.pid" tree child left n
  tree="$bs_root/bslive-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  bs_result=""
  bs_selftest_start BS_SELFTEST=outer BS_SELFTEST_STARTUP_SIGNAL=1 BS_SELFTEST_TREE="$tree" \
    BS_SELFTEST_PIDFILE="$pidfile" SILO_TEST_IMAGE="${SILO_TEST_IMAGE:-silo-silo:latest}"
  wait "$bs_job" 2>/dev/null
  bs_selftest_finish
  if ! read -r child < "$pidfile" 2>/dev/null; then bs_result="outer-not-started"; return; fi
  left="$( { ! kill -0 "$child" 2>/dev/null || echo "child $child"
             bs_agent_left "$tree"; pgrep -f -- "$tree"; } 2>/dev/null | grep . | sort -u)"
  [ -n "$left" ] || { bs_result="nothing-left"; return; }
  bs_result="left:$(wc -l <<< "$left")"
  # WHY: a child left running waits for the handshake forever; TERM runs its own cleanup.
  if tr '\0' ' ' < "/proc/$child/cmdline" 2>/dev/null | grep -F "$bs_self" >/dev/null; then
    kill -TERM "$child" 2>/dev/null
    n=0; while kill -0 "$child" 2>/dev/null && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n+1)); done
  fi
  bs_agent_sweep "$tree"
}
bs_agent_interrupts() {
  bs_agent_after INT group
  assert_eq "teardown: Ctrl-C with the fixture agent running but not registered leaves no container or network" \
    "nothing-left" "$bs_result"
  bs_agent_after TERM script
  assert_eq "teardown: SIGTERM with the fixture agent running but not registered leaves no container or network" \
    "nothing-left" "$bs_result"
  bs_agent_after none exit
  assert_eq "teardown: a normal exit after the fixture agent leaves no container or network" \
    "nothing-left" "$bs_result"
  bs_outer_after INT group
  assert_eq "teardown: Ctrl-C of the suite during the agent handshake leaves no container, network or process" \
    "nothing-left" "$bs_result"
  bs_outer_after TERM script
  assert_eq "teardown: SIGTERM to the suite during the agent handshake leaves no container, network or process" \
    "nothing-left" "$bs_result"
  bs_startup_after
  assert_eq "teardown: SIGTERM to the suite while it starts the agent step's child leaves no process, container or network" \
    "nothing-left" "$bs_result"
}
# inherited launch variables, live: a real launch of a tree without the sidecar is the same with
# browser_id and the DATA_* names exported
bs_inherited_live() {
  local tree="$bs_root/inherited-live" want got
  bs_tree "$tree" "$(printf 'version: 1\nworkspace: cwd\nname: bsinherited\nimage: %s' "${SILO_TEST_IMAGE:-silo-silo:latest}")"
  bs_inh_launch() {
    local out; out="$(bs_lrun "$tree/w" bash -c 'echo agent-ran; ls /sys/class/net | sort | tr "\n" " "
      touch /probe 2>/dev/null && echo root-writable || echo root-read-only')"
    echo "rc=$? $out"
  }
  # WHY: the first launch creates the home and reports it; only later launches are comparable.
  bs_lrun "$tree/w" true >/dev/null
  want="$(bs_with clean bs_inh_launch)"
  assert_contains "inherited, live: control: the agent ran" "$want" "rc=0 agent-ran"
  got="$(bs_with inherited bs_inh_launch)"
  assert_eq "inherited, live: launch with the browser off is unchanged" "$want" "$got"
}
if [ -n "${SILOAI_BROWSER_OFFLINE:-}" ]; then
  skip "browser sidecar live checks" "offline subset in quick; run bash test/40-browser-sidecar.sh"
elif ! have_cmd podman; then
  skip "browser sidecar live checks" "podman not installed"
elif ! have_image "${SILO_TEST_IMAGE:-silo-silo:latest}"; then
  skip "browser sidecar live checks" "agent image ${SILO_TEST_IMAGE:-silo-silo:latest} absent (set SILO_TEST_IMAGE)"
else
  bs_inherited_live
  bs_agent_interrupts
  bs_live
fi

if [ "$bs_test_standalone" = 1 ]; then t_summary; fi
