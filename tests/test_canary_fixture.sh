#!/bin/bash
. "$(dirname "$0")/lib.sh"
/usr/bin/python3 -B - "$RK_TEST_ROOT" <<'PY'
from pathlib import Path
import socket, subprocess, sys, tempfile
root=Path(sys.argv[1]); sys.path.insert(0,str(root/'tests'))
import canary_fixture
with tempfile.TemporaryDirectory() as folder:
    copy=Path(folder)/'kit-selftest'
    canary_fixture.copy_selftest(root/'plugins/routing-kit/bin/kit-selftest',copy)
    text=copy.read_text()
    # Execute the fixture's selector, including its real Python and socket binds.
    line=next(line.strip() for line in text.splitlines() if line.strip().startswith('canary_port=$('))
    port=int(subprocess.check_output(['/bin/bash','-c',line+'; printf "%s" "$canary_port"']))
    assert 12000 <= port < 30000
    sockets=[]
    try:
        for n in range(port,port+3):
            for kind in (socket.SOCK_STREAM,socket.SOCK_DGRAM):
                s=socket.socket(socket.AF_INET,kind); sockets.append(s); s.bind(('127.0.0.1',n))
    finally:
        for s in sockets:s.close()
    assert str(root/'plugins/routing-kit/bin') in text
PY
assert_eq 0 "$?" 'selftest fixture uses a real free port block outside the ephemeral range'
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
