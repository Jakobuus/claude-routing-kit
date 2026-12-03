#!/bin/bash
# Real lsof +D cannot walk mode 000: unknown keeps the whole copy.
. "$(dirname "$0")/cases/settle_setup.sh"
build locked-held
mkdir -p "$WT/node_modules/pkg/locked"
echo precious > "$WT/node_modules/pkg/locked/held"
( exec 9< "$WT/node_modules/pkg/locked/held"; exec sleep 60 ) & holder=$!
wait_sleep "$holder"
chmod 000 "$WT/node_modules/pkg/locked"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq 4 "$rc" 'mode 000 held file keeps the whole copy as unknown'
assert_contains "$out" 'error: lsof failed' 'the incomplete walk is reported'
assert_eq yes "$(quarantine_empty "$WT")" 'unknown copy was never moved'
# The reviewed adapter gives a generic error; the real command's diagnostic
# identifies the unreadable folder that prevented a complete answer.
warning=$("$LSOF_REAL" -a -u "$(id -u)" +D "$WT" 2>&1)
assert_contains "$warning" "$WT/node_modules/pkg/locked" 'real lsof names the unreadable folder'
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq 4 "$rc" 'mode 000 keeps the copy even after the holder exits'
assert_contains "$out" 'error: lsof failed' 'no holder does not make an unreadable walk complete'
assert_eq yes "$(quarantine_empty "$WT")" 'unreadable copy remains under its original name'
chmod 700 "$WT/node_modules/pkg/locked"
assert_eq precious "$(cat "$WT/node_modules/pkg/locked/held")" 'kept content is intact'
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq '0 deleted' "$rc $out" 'the readable copy settles once the holder exits'
assert_eq yes "$(gone "$WT")" 'readable copy is gone'
assert_eq notes "$(cat "$RUN/leftovers/debug.log")" 'leftovers were saved'
assert_eq yes "$(quarantine_empty "$WT")" 'quarantine is empty'
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
