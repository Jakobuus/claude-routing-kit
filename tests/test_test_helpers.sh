#!/bin/bash
. "$(dirname "$0")/lib.sh"
outer=$(mktmp)
lib=$(cd "$(dirname "$0")" && pwd -P)/lib.sh
mkdir -p "$outer/home" "$outer/tmp"
# Run in another shell so its EXIT cleanup is observed, not imitated.
out=$(HOME="$outer/home" XDG_CACHE_HOME="$outer/cache" TMPDIR="$outer/tmp" /bin/bash -c '
 . "$1"
 a=$(cachetmp) || exit 2
 b=$(cachetmp) || exit 3
 [ "$(dirname "$a")" = "$(dirname "$b")" ] || exit 4
 [ "$(cat "$(dirname "$a")/owner.pid")" = "$$" ] || exit 5
 case "$(uname)" in Darwin) base="$HOME/Library/Caches";; *) base="$XDG_CACHE_HOME";; esac
 case "$a" in "$base"/routing-kit-tests/run-*/rk-test.*) ;; *) exit 6;; esac
 echo "$a"
 assert_exit 0 output -- /bin/bash -c '\''test -e "$TMPDIR"/assert-exit.*'\''
 [ "$FAIL_COUNT" = 0 ]
' _ "$lib")
code=$?
assert_eq 0 "$code" 'cache fixtures share one owned per-file folder and assert_exit uses TMPDIR'
assert_eq no "$([ -e "$out" ] && echo yes || echo no)" 'cache fixture removed at exit'
assert_eq 0 "$(find "$outer/tmp" -mindepth 1 | wc -l | tr -d ' ')" 'helper temp files removed'
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
