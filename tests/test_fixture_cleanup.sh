#!/bin/bash
. "$(dirname "$0")/lib.sh"
/usr/bin/python3 -B "$(dirname "$0")/cleanup_checks.py"
assert_eq 0 "$?" 'fixture cleanup checks'
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
