#!/usr/bin/env bash
# WHY: the config reader is a line-based TOML subset; these cases pin where it differs from tomllib so a
# replacement cannot change a launch silently.

cs_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  cs_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

cs_dir="$(mktemp -d)"; T_TMP+=("$cs_dir")
cs_q() {
  SILOAI_CONFIG="$1" bash -c 'HERE="$1"; . "$HERE/lib/common.sh"; . "$HERE/lib/data-policy.sh"; eval "$2"' _ "$REPO" "$2" 2>&1
}
cs_cfg() { printf '%s' "$2" > "$cs_dir/$1.toml"; printf '%s' "$cs_dir/$1.toml"; }

f="$(cs_cfg prec $'[defaults]\npersist = "never"\ndata_env = "D"\nmount_creds = ""\n[agent.claude]\npersist = "always"\ndata_env = ""\n[agent.codex]\npersist = ""\n')"
assert_eq "setting: agent beats defaults"                 "always" "$(cs_q "$f" 'siloai_setting claude persist smart')"
assert_eq "setting: an empty agent value falls through"   "never"  "$(cs_q "$f" 'siloai_setting codex persist smart')"
assert_eq "setting: no agent section reads defaults"      "never"  "$(cs_q "$f" 'siloai_setting pi persist smart')"
assert_eq "setting: an empty defaults value is the default" "ro"   "$(cs_q "$f" 'siloai_setting pi mount_creds ro')"
assert_eq "setting: an absent key is the default"         "x"      "$(cs_q "$f" 'siloai_setting claude nothing x')"
assert_eq "data_setting: a present empty agent value wins" "|"     "$(cs_q "$f" 'printf "%s|" "$(siloai_data_setting claude data_env X)"')"
assert_eq "data_setting: an absent agent key reads defaults" "D"   "$(cs_q "$f" 'siloai_data_setting codex data_env X')"
assert_eq "data_setting: a present empty defaults value wins" "|"  "$(cs_q "$f" 'printf "%s|" "$(siloai_data_setting pi mount_creds X)"')"
assert_eq "data_setting: an absent key is the default"    "X"      "$(cs_q "$f" 'siloai_data_setting pi nothing X')"
assert_eq "lookup: present empty key -> status 0"          "|0"    "$(cs_q "$f" 'v="$(siloai_config_lookup agent.claude data_env)" && rc=0 || rc=$?; echo "$v|$rc"')"
assert_eq "lookup: absent key -> status 1"                 "|1"    "$(cs_q "$f" 'v="$(siloai_config_lookup agent.claude nothing)" && rc=0 || rc=$?; echo "$v|$rc"')"
assert_eq "lookup: no file -> status 1"                    "|1"    "$(cs_q "$cs_dir/absent.toml" 'v="$(siloai_config_lookup defaults persist)" && rc=0 || rc=$?; echo "$v|$rc"')"
assert_eq "get: no file -> empty, status 0"                "|0"    "$(cs_q "$cs_dir/absent.toml" 'v="$(siloai_config_get defaults persist)"; echo "$v|$?"')"
assert_eq "env: SILOAI_DATA_HARDEN beats the config"       "true"  "$(cs_q "$(cs_cfg h $'[defaults]\ndata_harden = "false"\n')" 'SILOAI_DATA_HARDEN=true; echo "${SILOAI_DATA_HARDEN:-$(siloai_data_setting claude data_harden false)}"')"

f="$(cs_cfg vals $'[defaults]\nbare = never\nbarec = never # c\nhash = "--a #b" # c\nesc = "a\\"b"\nlit = \'x\'\narr = ["a", "b"]\nnum = 4096\nbool = true\ndup = "first"\ndup = "second"\n  indented   =   "i"  \npersist_x = "px"\n# persist = "commented"\n')"
for kv in 'bare|never' 'barec|never' 'hash|--a #b' 'esc|a\' "lit|'x'" 'arr|["a", "b"]' 'num|4096' 'bool|true' \
          'dup|first' 'indented|i' 'persist|'; do
  assert_eq "subset: ${kv%%|*} reads as '${kv#*|}'" "${kv#*|}" "$(cs_q "$f" "siloai_config_get defaults ${kv%%|*}")"
done
f="$(cs_cfg secs $'[agent."claude"]\nargs = "q"\n[ agent.codex ] # c\nargs = "c"\n[agent.pi.sub]\nargs = "s"\nnot toml at all\n[defaults]\nlayer = "base"\n')"
assert_eq "subset: [agent.\"claude\"] is not [agent.claude]"   ""     "$(cs_q "$f" 'siloai_config_get agent.claude args')"
assert_eq "subset: [ agent.codex ] with a trailing comment"     "c"    "$(cs_q "$f" 'siloai_config_get agent.codex args')"
assert_eq "subset: [agent.pi.sub] is its own section"           ""     "$(cs_q "$f" 'siloai_config_get agent.pi args')"
assert_eq "subset: a non-TOML line does not hide later keys"    "base" "$(cs_q "$f" 'siloai_config_get defaults layer')"
f="$(cs_cfg crlf $'[defaults]\r\npersist = "never"\r\nbare = x\r\n')"
assert_eq "subset: CRLF quoted value"                           "never" "$(cs_q "$f" 'siloai_config_get defaults persist')"
assert_eq "subset: CRLF bare value"                             "x"     "$(cs_q "$f" 'siloai_config_get defaults bare')"
# WHY: tomllib rejects this whole file (bare value, duplicate key); the reader still serves every other key.
assert_eq "subset: tomllib rejects the values fixture (status)" "1" \
  "$(python3 -c 'import sys, tomllib; tomllib.load(open(sys.argv[1], "rb"))' "$cs_dir/vals.toml" >/dev/null 2>&1; echo $?)"

# WHY: the reader state must be global even when common.sh is sourced from inside a function (a `declare -A`
# there would be function-local and break the lookup under set -u).
f="$(cs_cfg fnsrc $'[defaults]\na = "v"\n')"
assert_eq "sourced from a function: lookup works under set -u" "v|0" \
  "$(SILOAI_CONFIG="$f" bash -c 'set -u; f() { . "$1/lib/common.sh"; }; f "$1"; v="$(siloai_config_lookup defaults a)"; echo "$v|$?"' _ "$REPO" 2>&1)"
assert_eq "sourced from a function: setting works under set -u" "v" \
  "$(SILOAI_CONFIG="$f" bash -c 'set -u; f() { . "$1/lib/common.sh"; }; f "$1"; siloai_setting claude a x' _ "$REPO" 2>&1)"

# WHY: the old awk reader printed an empty line for a present empty value, kept blanks of an unclosed header.
f="$(cs_cfg emptyv $'[defaults]\ne = ""\n[agent.x \nargs = "no"\n')"
assert_eq "get: a present empty value prints one empty line" "1" "$(cs_q "$f" 'siloai_config_get defaults e | wc -l')"
assert_eq "get: an absent key prints nothing"                "0" "$(cs_q "$f" 'siloai_config_get defaults nope | wc -l')"
assert_eq "subset: an unclosed header [agent.x  matches no section" "" "$(cs_q "$f" 'siloai_config_get agent.x args')"

cs_bn() { bash -c '. "$1/lib/common.sh"; _siloai_basename_var b "$2"; printf "%s" "$b"' _ "$REPO" "$1"; }
for bn in / // /a/ a/b/ a/b b/// x; do
  assert_eq "basename_var '$bn' equals basename(1)" "$(basename -- "$bn")" "$(cs_bn "$bn")"
done

if [ "$cs_test_standalone" = 1 ]; then t_summary; fi
