#!/bin/bash
. "$(dirname "$0")/lib.sh"
root=$(cd "$(dirname "$0")" && pwd -P)
# A TERM-ignoring command must still be killed. Outer Python limit makes regression finite.
/usr/bin/python3 -B - "$root/lib.sh" <<'PY'
import os, signal, subprocess, sys
p = subprocess.Popen(['/bin/bash', '-c', '. "$1"; run_with_timeout 1 /bin/bash -c \'trap "" TERM; while :; do sleep 1; done\'; rc=$?; echo "rc=$rc"; test "$rc" = 124', '_', sys.argv[1]],
                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
try:
    out, err = p.communicate(timeout=8)
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    raise AssertionError('run_with_timeout did not escalate TERM to KILL')
assert p.returncode == 0, (out, err)
PY
assert_eq 0 "$?" 'timeout kills a TERM-ignoring build'
assert_exit 7 'timeout preserves child status' -- run_with_timeout 5 /bin/bash -c 'exit 7'
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
