"""Bound a test command, including job-control groups it creates (Python 3.9)."""
import os
import signal
import subprocess
import sys


def session_pids(sid):
    # Job control splits process groups. getsid still identifies orphaned timeout watchers.
    result = subprocess.run(['ps', '-axo', 'pid='], capture_output=True, text=True, check=True)
    found = []
    for value in result.stdout.split():
        try:
            pid = int(value)
            if os.getsid(pid) == sid:
                found.append(pid)
        except (ProcessLookupError, PermissionError):
            pass
    return found


def stop_session(sid, sig):
    for pid in session_pids(sid):
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            pass


def main():
    seconds = float(sys.argv[1])
    proc = subprocess.Popen(sys.argv[2:], start_new_session=True)
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda number, frame: stop_session(proc.pid, number))
    timed_out = False
    try:
        try:
            code = proc.wait(timeout=seconds)
        except subprocess.TimeoutExpired:
            timed_out = True
            stop_session(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                stop_session(proc.pid, signal.SIGKILL)
                proc.wait()
            code = 124
    finally:
        stop_session(proc.pid, signal.SIGKILL)
    return 124 if timed_out else (128 - code if code < 0 else code)


if __name__ == '__main__':
    sys.exit(main())
