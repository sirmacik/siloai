#!/usr/bin/env bash
# Gate for shell scripts: fail on shellcheck findings that are not in a committed baseline (ticket-160).
#   usage: shellcheck-gate.sh [--exclude <dir>]... <root> <baseline>   exit 0 clean, 1 new findings, 2 error, 3 no shellcheck,
#                                                                      4 not a Git checkout
#   usage: shellcheck-gate.sh [--exclude <dir>]... --print <root>      print the current findings as a new baseline
# The scripts are the files Git tracks under <root> that end in .sh or .bash or start with a bash or sh
# shebang, outside each --exclude directory (relative to <root>); submodules are not entered. The baseline
# holds "<path>\t<code>\t<count>" per file and code, so moved lines do not count as new; a count above the
# baseline, or a new file and code pair, fails the gate. Lower counts pass and are reported, so the
# baseline can be tightened with --print. The baseline header names the shellcheck version it was made with;
# the supported version is shellcheck 0.12.0 (ticket-211), and a different version only produces a warning.
set -uo pipefail

usage() { sed -n '3,5p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
print=0 excludes=()
while [ $# -gt 0 ]; do
  case "$1" in
    --print) print=1; shift ;;
    --exclude) [ -n "${2:-}" ] || usage; excludes+=("${2%/}/"); shift 2 ;;
    *) break ;;
  esac
done
root="${1:-}"; baseline="${2:-}"
{ [ -n "$root" ] && [ -d "$root" ]; } || usage
[ "$print" = 1 ] || [ -n "$baseline" ] || usage

if ! command -v shellcheck >/dev/null 2>&1; then
  echo "shellcheck-gate: SKIP: shellcheck is not installed; the shellcheck baseline gate did not run" >&2
  exit 3
fi
version="$(shellcheck --version | sed -n 's/^version: //p')"

git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || { echo "shellcheck-gate: $root is not a Git checkout; the tracked scripts are unknown" >&2; exit 4; }
scripts=()
while IFS= read -r -d '' f; do
  { [ -f "$root/$f" ] && [ ! -L "$root/$f" ]; } || continue
  for x in ${excludes[@]+"${excludes[@]}"}; do [[ "$f" != "$x"* ]] || continue 2; done
  case "$f" in
    *.sh|*.bash) scripts+=("$f") ;;
    # WHY: pipefail-safe: head reads at most 64 bytes directly from the file, and only the first line reaches grep.
    *) head -c 64 "$root/$f" 2>/dev/null | head -n 1 | grep -qE '^#! *(/usr/bin/env +)?(/usr/bin/|/bin/)?(ba)?sh( |$)' \
         && scripts+=("$f") ;;
  esac
done < <(git -C "$root" ls-files -z)
[ "${#scripts[@]}" -gt 0 ] || { echo "shellcheck-gate: no shell scripts tracked under $root" >&2; exit 2; }

# WHY: --norc keeps a caller's ~/.shellcheckrc out; -x with SCRIPTDIR follows the repo's own source
# directives the same way on every host. A file sourced by several scripts is reported once per finding.
raw="$(mktemp)" || exit 2
trap 'rm -f "$raw"' EXIT
(cd "$root" && shellcheck --norc -x --source-path=SCRIPTDIR -f json1 "${scripts[@]}") >"$raw" 2>/dev/null; rc=$?
# WARN: shellcheck exits 1 for findings; anything above 1 means a file was not checked, so fail closed.
[ "$rc" -le 1 ] || { echo "shellcheck-gate: shellcheck exited $rc" >&2; exit 2; }
if [ "$print" = 0 ]; then
  [ -r "$baseline" ] || { echo "shellcheck-gate: cannot read the baseline $baseline" >&2; exit 2; }
  base_version="$(sed -nE '1s/^# shellcheck ([^ ]+) baseline:.*/\1/p' "$baseline")"
  [ "$base_version" = "$version" ] || \
    echo "shellcheck-gate: WARN: baseline made with shellcheck ${base_version:-unknown}, running $version; new codes may come from the version" >&2
fi

# WHY: the structured json1 report, not the gcc text, so a path with a colon or an odd message cannot drop
# a finding. Every diagnostic must name a file and a code, or the gate fails closed (exit 2).
result="$(python3 -I - "$raw" "$rc" "$print" "$version" "${baseline:-}" <<'PY'
import json, sys
raw, rc, mode, version, baseline = sys.argv[1:6]
def die(msg):
    print(f"shellcheck-gate: {msg}", file=sys.stderr); sys.exit(2)
try:
    with open(raw, encoding="utf-8") as fh:
        comments = json.load(fh).get("comments")
except (OSError, ValueError, AttributeError) as exc:
    die(f"unreadable shellcheck report: {exc}")
if not isinstance(comments, list):
    die("the shellcheck report has no comments list")
seen, current = set(), {}
for c in comments:
    f, code = (c.get("file"), c.get("code")) if isinstance(c, dict) else (None, None)
    if not isinstance(f, str) or not f or any(ch in f for ch in "\t\r\n") or not isinstance(code, int):
        die(f"unusable diagnostic in the shellcheck report: {c!r:.200}")
    where = (f, c.get("line"), c.get("column"), code)
    if where in seen:
        continue
    seen.add(where)
    key = (f, f"SC{code}")
    current[key] = current.get(key, 0) + 1
if rc == "1" and not current:
    die("shellcheck exited 1 but reported no finding")
if mode == "1":
    print(f"# shellcheck {version} baseline: <path>\\t<code>\\t<count>; regenerate with shellcheck-gate.sh --print")
    for (f, code), n in sorted(current.items()):
        print(f"{f}\t{code}\t{n}")
    sys.exit(0)
base = {}
with open(baseline, encoding="utf-8") as fh:
    for no, line in enumerate(fh, 1):
        line = line.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) != 3 or not parts[2].isdigit():
            die(f"{baseline}:{no}: malformed baseline row")
        base[(parts[0], parts[1])] = int(parts[2])
out = []
for key in sorted(set(base) | set(current)):
    was, now = base.get(key, 0), current.get(key, 0)
    if now != was:
        out.append(f"{'NEW' if now > was else 'FEWER'} {key[0]} {key[1]}: {now} (baseline {was})")
print("\n".join(out))
PY
)"; py_rc=$?
[ "$py_rc" = 0 ] || exit 2
if [ "$print" = 1 ]; then printf '%s\n' "$result"; exit 0; fi

echo "shellcheck-gate: shellcheck $version over ${#scripts[@]} scripts in $root"
fewer="$(grep -c '^FEWER ' <<<"$result")"
[ "$fewer" = 0 ] || echo "shellcheck-gate: $fewer file and code pairs are below the baseline; tighten it with --print"
if grep -q '^NEW ' <<<"$result"; then
  grep '^NEW ' <<<"$result"
  echo "shellcheck-gate: new findings; run: cd $root && shellcheck -x --source-path=SCRIPTDIR <file>" >&2
  exit 1
fi
exit 0
