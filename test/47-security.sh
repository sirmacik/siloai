#!/usr/bin/env bash
# 47-security.sh — the hermetic security suites and the shellcheck baseline gate (ticket-160).
# Runs every test/security-*.py (security-data.py in full) and test/image-secret-scan-test.py side by side
# from an empty directory, each under python3 -I unless named below, and
# reports each as one result. A suite that is not hermetic is a named skip with its reason, never left out.
# Then the shellcheck gate: tracked shell scripts against test/fixtures/shellcheck-baseline.tsv, failing on
# new findings only; without shellcheck on the host it is a loud skip.
# Standalone: bash test/47-security.sh   (also sourced by test.sh quick and test.sh security)

sec_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  sec_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

if ! sec_root="$(mktemp -d)" || [ -z "$sec_root" ]; then
  fail "security: cannot create a scratch directory"
  # WHY: sourced by test.sh, return ends only this phase; run standalone, return fails and exit takes over.
  return 1 2>/dev/null || { [ "$sec_standalone" = 0 ] || t_summary; exit 1; }
fi
# shellcheck disable=SC2031 # WHY: T_TMP is this phase's own list; t_job's subshell copy is separate by design
T_TMP+=("$sec_root")
mkdir -p "$sec_root/cwd"

# "<name>|<python flags>|<path under src/siloai>|<arguments>"; @RESULT@ becomes one argument, a result path
# WHY: security-network.py imports test/network_fixture.py from its own directory, which -I (through -P)
# takes off sys.path; -E -s keeps the rest of isolated mode (no PYTHON* variables, no user site).
sec_suites=(
  "security-data.py|-I|test/security-data.py|"
  "security-diagnostics.py|-I|test/security-diagnostics.py|"
  "security-hardening.py|-I|test/security-hardening.py|"
  "security-matrix.py|-I|test/security-matrix.py|--self-check --result @RESULT@"
  "security-network.py|-E -s|test/security-network.py|"
  "security-primitives.py|-I|test/security-primitives.py|"
  "security-trusted.py|-I|test/security-trusted.py|"
  "security-workspace.py|-I|test/security-workspace.py|"
  "image-secret-scan-test.py|-I|test/image-secret-scan-test.py|"
)
# "<name>|<reason>": suites this phase does not run, reported as skips.
sec_skips=(
  "security-vm.py|boots a QEMU VM from the built qcow2 through silo-vm.sh (needs KVM, dist/ artifacts and minutes); run it by hand, see docs/testing.md"
)

# WARN: every security-*.py must be listed above, so a new suite cannot silently stay out of quick.
sec_listed=" "
for s in "${sec_suites[@]}" "${sec_skips[@]}"; do sec_listed+="${s%%|*} "; done
for f in "$REPO"/test/security-*.py; do
  assert_contains "security: $(basename "$f") is run or a named skip" "$sec_listed" " $(basename "$f") "
done

sec_timeout=()
! have_cmd timeout || sec_timeout=(timeout 900)
sec_pids=()
for i in "${!sec_suites[@]}"; do
  IFS='|' read -r sec_name sec_flags sec_path sec_args <<<"${sec_suites[$i]}"
  read -ra sec_flagv <<<"$sec_flags"; read -ra sec_argv <<<"$sec_args"
  for sec_j in "${!sec_argv[@]}"; do [ "${sec_argv[$sec_j]}" != @RESULT@ ] || sec_argv[sec_j]="$sec_root/result-$i.json"; done
  ( cd "$sec_root/cwd" && ${sec_timeout[@]+"${sec_timeout[@]}"} python3 "${sec_flagv[@]}" "$REPO/$sec_path" \
      ${sec_argv[@]+"${sec_argv[@]}"} ) \
    >"$sec_root/$i.log" 2>&1 </dev/null &
  sec_pids+=("$!")
done
for i in "${!sec_suites[@]}"; do
  IFS='|' read -r sec_name _ _ _ <<<"${sec_suites[$i]}"
  wait "${sec_pids[$i]}"; sec_rc=$?
  sec_skipped="$(sed -nE 's/^OK \(skipped=([0-9]+)\)$/\1/p' "$sec_root/$i.log" | tail -n 1)"
  if [ "$sec_rc" = 0 ]; then
    ok "security: $sec_name passes${sec_skipped:+ ($sec_skipped tests skipped inside: live, opt-in or private layer only)}"
  else
    tail -n 15 "$sec_root/$i.log" | sed 's/^/    /'
    fail "security: $sec_name passes" "exit $sec_rc"
  fi
done
for s in "${sec_skips[@]}"; do skip "security: ${s%%|*}" "${s#*|}"; done

sec_gate="$REPO/test/shellcheck-gate.sh"
sec_fake="$sec_root/fake-shellcheck"; mkdir -p "$sec_fake"
for sec_case in "1|garbage output" "2|cannot read file"; do
  fake_runtime "$sec_fake/shellcheck" "[ \"\$1\" = --version ] && { echo 'version: 0.0.0'; exit 0; }
echo '${sec_case#*|}'; exit ${sec_case%%|*}"
  assert_eq "shellcheck gate: shellcheck exit ${sec_case%%|*} with no parsed finding fails closed" "2" \
    "$(PATH="$sec_fake:$PATH" bash "$sec_gate" "$REPO" "$REPO/test/fixtures/shellcheck-baseline.tsv" >/dev/null 2>&1; echo $?)"
done
# shellcheck disable=SC2016 # WHY: the fixture scripts hold a literal $1 for the gate to find
if ! have_cmd shellcheck; then
  echo "SKIP: shellcheck is not installed; the shellcheck baseline gate did not run (install shellcheck to enable it)" >&2
  skip "shellcheck: baseline gate" "SKIP: shellcheck is not installed"
  assert_eq "shellcheck: the gate reports a missing shellcheck as exit 3" "3" \
    "$(PATH=/nonexistent /bin/bash "$sec_gate" "$REPO" "$REPO/test/fixtures/shellcheck-baseline.tsv" >/dev/null 2>&1; echo $?)"
else
  sec_fx="$sec_root/gate-fixture"
  mkdir -p "$sec_fx/drafts"
  printf '#!/usr/bin/env bash\necho $1\n' >"$sec_fx/a.sh"
  printf '#!/bin/sh\ncd /tmp\n' >"$sec_fx/tool"
  printf '#!/usr/bin/env bash\necho $1\n' >"$sec_fx/drafts/spike.sh"
  printf 'not a script\n' >"$sec_fx/notes.txt"
  git -C "$sec_fx" init -q && git -C "$sec_fx" add -A
  bash "$sec_gate" --exclude drafts --print "$sec_fx" >"$sec_root/fx-base.tsv" 2>/dev/null
  sec_out="$(bash "$sec_gate" --exclude drafts "$sec_fx" "$sec_root/fx-base.tsv" 2>&1)"; sec_rc=$?
  assert_eq       "shellcheck gate: a matching baseline passes" "0" "$sec_rc"
  assert_contains "shellcheck gate: scripts by extension and shebang, drafts excluded" "$sec_out" "over 2 scripts"
  printf '#!/usr/bin/env bash\necho $1 $2\n' >"$sec_fx/a.sh"
  sec_out="$(bash "$sec_gate" --exclude drafts "$sec_fx" "$sec_root/fx-base.tsv" 2>&1)"; sec_rc=$?
  assert_eq       "shellcheck gate: a new finding fails" "1" "$sec_rc"
  assert_contains "shellcheck gate: the new finding is named" "$sec_out" "NEW a.sh SC2086: 2 (baseline 1)"
  printf '#!/usr/bin/env bash\necho "$1"\n' >"$sec_fx/a.sh"
  sec_out="$(bash "$sec_gate" --exclude drafts "$sec_fx" "$sec_root/fx-base.tsv" 2>&1)"; sec_rc=$?
  assert_eq       "shellcheck gate: a fixed finding passes" "0" "$sec_rc"
  assert_contains "shellcheck gate: and says the baseline can be tightened" "$sec_out" "below the baseline"
  printf '#!/usr/bin/env bash\necho $1\n' >"$sec_fx/odd:name.sh"; git -C "$sec_fx" add -A
  sec_out="$(bash "$sec_gate" --exclude drafts "$sec_fx" "$sec_root/fx-base.tsv" 2>&1)"; sec_rc=$?
  assert_eq       "shellcheck gate: a finding in a path with a colon fails" "1" "$sec_rc"
  assert_contains "shellcheck gate: and is named" "$sec_out" "NEW odd:name.sh SC2086: 1 (baseline 0)"
  head -n 1 "$sec_root/fx-base.tsv" >"$sec_root/fx-empty.tsv"
  sec_out="$(bash "$sec_gate" --exclude drafts "$sec_fx" "$sec_root/fx-empty.tsv" 2>&1)"; sec_rc=$?
  assert_eq       "shellcheck gate: an empty baseline fails on every finding" "1" "$sec_rc"
  assert_contains "shellcheck gate: and names them" "$sec_out" "NEW odd:name.sh SC2086: 1 (baseline 0)"
  printf 'a.sh\tSC2086\n' >"$sec_root/fx-bad.tsv"
  sec_out="$(bash "$sec_gate" --exclude drafts "$sec_fx" "$sec_root/fx-bad.tsv" 2>&1)"; sec_rc=$?
  assert_eq       "shellcheck gate: a malformed baseline row fails closed" "2" "$sec_rc"

  # WHY: core/vendor holds third-party Go scripts (mkall.sh, mkerrors.sh) that this repository does not own or edit (ticket-211).
  sec_out="$(bash "$sec_gate" --exclude core/vendor "$REPO" "$REPO/test/fixtures/shellcheck-baseline.tsv" 2>&1)"; sec_rc=$?
  case "$sec_rc" in
    0) ok "shellcheck: no findings above test/fixtures/shellcheck-baseline.tsv" ;;
    4) skip "shellcheck: baseline gate" "not a Git checkout, so the tracked scripts are unknown" ;;
    *) printf '%s\n' "$sec_out" | sed 's/^/    /'
       fail "shellcheck: no findings above test/fixtures/shellcheck-baseline.tsv" "gate exited $sec_rc" ;;
  esac
fi

if [ "$sec_standalone" = 1 ]; then
  t_summary
fi
