#!/bin/bash
# Diagnostic capture must survive a failed build and a failed assertion.
. "$(dirname "$0")/lib.sh"
log=$(mktmp)/log
/bin/bash -c '
 . "$1/tests/lib.sh"
 . "$1/tests/gemini-evidence.sh"
 h=$(mktmp)
 export ROUTING_KIT_HOME="$h" KIT_AGY_BIN=/nonexistent
 mkdir -p "$h/runs/example/wt" "$h/retained/moved"
 echo work > "$h/retained/moved/changed"
 echo answer-evidence > "$h/runs/example/result.md"
 echo manifest-evidence > "$h/runs/example/manifest.json"
 echo stderr-evidence > "$h/runs/example/agy.stderr"
 "$GEMINI_BUILD" --repo /nonexistent --name evidence --brief /nonexistent >/dev/null 2>&1
 printf "#!/bin/sh\necho stdout-marker\necho stderr-marker >&2\nexit 7\n" > "$h/builder"
 chmod +x "$h/builder"
 "$GEMINI_BUILD" --builder "$h/builder" >/dev/null 2>&1
 assert_eq 7 "$?" '"'"'explicit builder status'"'"'
 assert_eq expected wrong forced-evidence
 exit 1
' bash "$RK_TEST_ROOT" >"$log" 2>&1
assert_eq 1 "$?" 'diagnostic fixture fails'
for evidence in forced-evidence stdout stderr result.md answer-evidence manifest.json manifest-evidence agy.stderr stderr-evidence retained/moved/changed 'no such brief' stdout-marker stderr-marker; do
 assert_contains "$(cat "$log")" "$evidence" "failure log contains $evidence"
done
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
