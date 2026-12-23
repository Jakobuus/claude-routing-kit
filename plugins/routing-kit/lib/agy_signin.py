"""Is the Gemini CLI (agy) signed in? The one place that knows how to ask.

`agy login --status` answers from wherever agy keeps the sign-in (system keyring, or a file when there is
no keyring) and never opens a browser. The file alone proves nothing: agy uses it only as a fallback and
may delete it while signed in.

  state(binary=None, timeout=20) -> 'in' | 'out' | 'unknown'
  agy_signin.py [BINARY]    exit 0 signed in; 3 signed out; 4 could not check; one line on stderr
"""
import os
import signal
import subprocess
import sys

SIGNED_OUT = 'Gemini (agy) is not signed in: run `agy` once and sign in, then retry'
UNKNOWN = 'could not check the Gemini sign-in (no answer from Google): retry later'
# agy exits 1 for "signed out" and for every other failure (offline, keyring locked): only its words tell.
SAYS_SIGNED_OUT = 'not signed in'


def state(binary=None, timeout=20):
    binary = binary or os.environ.get('KIT_AGY_BIN') or 'agy'
    if '/' in binary:
        binary = os.path.abspath(binary)
    try:
        # From the home folder: a project folder could carry its own agy configuration.
        proc = subprocess.Popen([binary, 'login', '--status'], cwd=os.path.expanduser('~'), stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    except OSError:
        return 'unknown'
    try:
        out, _ = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            proc.communicate(timeout=2)   # a helper that left the group may still hold the pipe: do not wait for it
        except subprocess.TimeoutExpired:
            proc.stdout.close()
        return 'unknown'
    if proc.returncode == 0:
        return 'in'
    return 'out' if proc.returncode == 1 and SAYS_SIGNED_OUT in out.decode('utf-8', 'replace').lower() else 'unknown'


def main(args):
    answer = state(args[0] if args else None)
    if answer == 'in':
        return 0
    print(SIGNED_OUT if answer == 'out' else UNKNOWN, file=sys.stderr)
    return 3 if answer == 'out' else 4


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
