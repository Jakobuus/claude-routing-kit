#!/bin/bash
# Real git must finish even when Bash 3.2 calls it from an EXIT/signal trap.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
/usr/bin/python3 -I -B - "$ROOT/plugins/routing-kit/bin/kit-common" <<'PY'
import os, signal, subprocess, sys
for ending in ('exit 143', 'kill -TERM $$'):
    script = '. "$1"; trap \'kit_git --version\' EXIT; trap \'exit 143\' TERM; ' + ending
    env = dict(HOME=os.environ['HOME'], PATH='/usr/bin:/bin:/usr/sbin:/sbin', LC_ALL=os.environ.get('LC_ALL', 'C'))
    proc = subprocess.Popen(['/bin/bash', '-c', script, '_', sys.argv[1]], env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    try:
        out, err = proc.communicate(timeout=15)
    except subprocess.TimeoutExpired:
        # Job control gives the watcher its own group; collect descendants before killing the parent.
        rows = subprocess.check_output(['ps', '-axo', 'pid=,ppid=']).decode().splitlines()
        children = {proc.pid}
        for _ in range(5):
            children.update(int(p) for row in rows for p, parent in [row.split()] if int(parent) in children)
        for pid in children:
            try: os.kill(pid, signal.SIGKILL)
            except ProcessLookupError: pass
        raise AssertionError('git called from EXIT trap left its timeout watcher holding output open')
    assert proc.returncode == 143, (proc.returncode, err)
    assert b'git version ' in out, (out, err)
PY
echo 'PASS 2 / FAIL 0'
