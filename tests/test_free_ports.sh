#!/bin/bash
. "$(dirname "$0")/lib.sh"
/usr/bin/python3 -B - "$(dirname "$0")" <<'PY'
import socket,sys
from unittest.mock import patch, Mock
sys.path.insert(0,sys.argv[1])
import free_ports
held=socket.socket(); held.bind(('127.0.0.1',0))
busy=held.getsockname()[1]
real=free_ports.random.SystemRandom()
chooser=Mock()
choices=iter([busy])
chooser.randrange.side_effect=lambda *args: next(choices, None) or real.randrange(*args)
with patch.object(free_ports.random, 'SystemRandom', return_value=chooser):
    ports=free_ports.free_blocks(4)
assert len(ports)==len(set(ports))==4
assert all(not (p <= busy < p+3) for p in ports)
sockets=[]
try:
    for p in ports:
        for n in range(p,p+3):
            for kind in (socket.SOCK_STREAM,socket.SOCK_DGRAM):
                s=socket.socket(socket.AF_INET,kind); sockets.append(s); s.bind(('127.0.0.1',n))
finally:
    for s in sockets: s.close()
    held.close()
PY
assert_eq 0 "$?" 'free disjoint canary port blocks accept real TCP and UDP binds'
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
