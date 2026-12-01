#!/bin/bash
# lib/with_lock.py: run a command under a lock the kernel holds.
. "$(dirname "$0")/lib.sh"
LIB="$(cd "$(dirname "$0")/.." && pwd -P)/plugins/routing-kit/lib"
WL="$LIB/with_lock.py"
PY=/usr/bin/python3
[ -x "$PY" ] || PY=$(command -v python3)
T=$(mktmp) || exit 1
L="$T/x.lock"

# runs the command and returns its status, output and input pass through
out=$("$PY" -I "$WL" "$L" -- sh -c 'echo hello; read x; echo "got $x"; exit 7' <<< 'abc'); rc=$?
assert_eq 7 "$rc" "returns the command's exit status"
assert_eq "hello
got abc" "$out" "stdin and stdout pass through"
[ -f "$L" ] && [ ! -L "$L" ] && pass || fail "the lock file is created as a regular file"
out=$("$PY" -I "$WL" "$L" -- sh -c 'echo "$WL_ENV"' 2>&1); assert_eq "" "$out" "environment is the caller's (unset stays unset)"
out=$(WL_ENV=kept "$PY" -I "$WL" "$L" -- sh -c 'echo "$WL_ENV"'); assert_eq kept "$out" "environment passes through"
"$PY" -I "$WL" "$L" -- sh -c 'echo err >&2' 2>"$T/err"; assert_eq err "$(cat "$T/err")" "stderr passes through"
"$PY" -I "$WL" "$L" -- true; assert_eq 0 "$?" "status 0 passes through"

# a second holder gets 75 and nothing is run or printed while the first runs
"$PY" -I "$WL" "$L" -- sh -c 'echo $$ > "$1"; exec sleep 30' _ "$T/holder.pid" >/dev/null 2>&1 &
holder=$!
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$T/holder.pid" ] && break; sleep 0.25; done
out=$("$PY" -I "$WL" "$L" -- sh -c 'touch "$1"; echo ran' _ "$T/second-ran" 2>&1); rc=$?
assert_eq 75 "$rc" "a second holder exits 75"
assert_eq "" "$out" "a second holder prints nothing"
[ ! -e "$T/second-ran" ] && pass || fail "a second holder runs nothing"

# signals reach the child: TERM to the helper ends the 30 s sleep with 128+15
kill -TERM "$holder"; wait "$holder"; rc=$?
assert_eq 143 "$rc" "TERM is passed on and the status is 128+signal"
kill "$(cat "$T/holder.pid")" 2>/dev/null
out=$("$PY" -I "$WL" "$L" -- sh -c 'echo free'); assert_eq free "$out" "the lock is free after the holder ended"

# a child killed by a signal: 128+signal
"$PY" -I "$WL" "$L" -- sh -c 'kill -KILL $$'; assert_eq 137 "$?" "a child killed by a signal gives 128+signal"

# the lock lasts until the last holder exits: the helper killed with SIGKILL does not free it while the
# command it ran (the child) is still running; once the child is gone it is free again (no age rule).
"$PY" -I "$WL" "$L" -- sleep 30 >/dev/null 2>&1 &
holder=$!
sleep 1
"$PY" -I "$WL" "$L" -- true >/dev/null 2>&1; assert_eq 75 "$?" "held while the holder runs"
pg=$(pgrep -P "$holder" | head -1)
kill -KILL "$holder"; wait "$holder" 2>/dev/null
"$PY" -I "$WL" "$L" -- true >/dev/null 2>&1; assert_eq 75 "$?" "still held after the helper was killed with SIGKILL while its child runs"
out=$("$PY" -I "$WL" "$L" -- sh -c 'touch "$1"; echo ran' _ "$T/third-ran" 2>&1); assert_eq "" "$out" "a second holder prints nothing while only the child is left"
[ ! -e "$T/third-ran" ] && pass || fail "a second holder runs nothing while only the child is left"
[ -z "$pg" ] || kill "$pg" 2>/dev/null
out=
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  out=$("$PY" -I "$WL" "$L" -- sh -c 'echo free' 2>/dev/null) && break
  sleep 0.25
done
assert_eq free "$out" "free again once the child ended"
# the lock file is old and left behind: taking it needs no takeover
touch -t 202001010000 "$L"
out=$("$PY" -I "$WL" "$L" -- sh -c 'echo free'); assert_eq free "$out" "an old lock file left behind is no obstacle"

# a link at LOCKFILE is refused and its target untouched
echo precious > "$T/target"
ln -s "$T/target" "$T/link.lock"
out=$("$PY" -I "$WL" "$T/link.lock" -- sh -c 'echo ran' 2>&1); rc=$?
[ "$rc" -ne 0 ] && [ "$rc" -ne 75 ] && [ "$out" != ran ] && pass || fail "a link at LOCKFILE is refused (rc=$rc out=$out)"
assert_eq precious "$(cat "$T/target")" "the link's target is untouched"
mkdir "$T/dir.lock"
"$PY" -I "$WL" "$T/dir.lock" -- true >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && [ "$rc" -ne 75 ] && pass || fail "a folder at LOCKFILE is refused"

# usage errors: exit 2, one line
for args in "" "$L" "$L --" "$L true" "-- true"; do
  # shellcheck disable=SC2086
  out=$("$PY" -I "$WL" $args 2>&1 >/dev/null); rc=$?
  assert_eq 2 "$rc" "usage error exits 2 for [$args]"
  assert_eq 1 "$(printf '%s\n' "$out" | grep -c .)" "usage error is one line for [$args]"
done
"$PY" -I "$WL" "$L" -- /no/such/command >/dev/null 2>&1; assert_eq 127 "$?" "a command that does not exist exits 127"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
