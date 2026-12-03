#!/bin/bash
. "$(dirname "$0")/lib.sh"
python3 "$(dirname "$0")/runner_checks.py"
code=$?
assert_eq 0 "$code" 'runner acceptance checks'
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
