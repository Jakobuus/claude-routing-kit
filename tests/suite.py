"""Parallel shell files with private scratch and ordered, complete output (Python 3.9)."""
import concurrent.futures
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from suite_cleanup import sweep_cache, sweep_home, safe_fs
from timeout import stop_session


def default_jobs():
    for command in (['sysctl', '-n', 'hw.ncpu'], ['nproc']):
        try:
            value = subprocess.check_output(command, stderr=subprocess.DEVNULL, timeout=5).strip()
            if int(value) > 0:
                return int(value)
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
    return 1


def canaries():
    try:
        return {p.name for p in Path.home().glob('.routing-kit-canary-*')}
    except OSError:
        return set()


def run_file(path, logs):
    started = time.monotonic()
    # Do not inherit a caller's TMPDIR: it may be a registered kit-scratch root.
    private = Path(tempfile.mkdtemp(prefix='rk-suite-', dir='/tmp')).resolve()
    log = logs / (path.name + '.log')
    env = dict(os.environ, TMPDIR=str(private), RK_TESTS_PRIVATE_TMP='1')
    code = 1
    leaked = 0
    try:
        with log.open('wb') as output:
            proc = subprocess.Popen(['/bin/bash', str(path)], cwd=str(path.parent.parent), env=env,
                                    stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
            try:
                # Last resort for tests that hang outside a bounded build invocation.
                code = proc.wait(timeout=1800)
            except subprocess.TimeoutExpired:
                stop_session(proc.pid, signal.SIGKILL)
                proc.wait()
                output.write(b'FAIL: test file exceeded 1800 seconds\n')
                code = 124
        stop_session(proc.pid, signal.SIGKILL)
        leaked = len(list(private.iterdir()))
    finally:
        try:
            parent = safe_fs.open_dir(str(private.parent))
            try:
                safe_fs.delete_disposable(parent, private.name, missing_ok=True)
            finally:
                os.close(parent)
        except OSError as error:
            with log.open('ab') as output:
                output.write(('FAIL: private temp cleanup: %s\n' % error).encode())
            code = 1
    return log, code, leaked, time.monotonic() - started


def main():
    started = time.monotonic()
    value = os.environ.get('RK_TEST_JOBS')
    if value is not None and (not value.isascii() or not value.isdigit() or int(value) < 1):
        print('FAIL: RK_TEST_JOBS must be a positive integer')
        print('PASS 0 / FAIL 1')
        return 1
    jobs = int(value) if value is not None else default_jobs()
    sweep_cache()
    sweep_home()
    before = canaries()
    files = sorted(path for path in Path(__file__).resolve().parent.glob('test_*.sh') if path.is_file())
    passed = failed = 0
    any_fail = False
    with tempfile.TemporaryDirectory(prefix='rk-suite-logs-', dir='/tmp') as folder:
        with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
            # Long files first avoids leaving one expensive file alone at the end.
            # Submission order is private; printing and single-job execution stay alphabetical.
            execution = files if jobs == 1 else sorted(files, key=lambda path: (-path.stat().st_size, path.name))
            pending = {path: pool.submit(run_file, path, Path(folder)) for path in execution}
            for path in files:
                future = pending[path]
                try:
                    log, code, leaked, elapsed = future.result()
                    out = log.read_text(errors='replace')
                except Exception as error:
                    out, code, leaked, elapsed = 'FAIL: %s: %s\n' % (path.name, error), 1, 0, 0
                print(out, end='' if out.endswith('\n') else '\n', flush=True)
                print('File time: %s %.2f seconds' % (path.name, elapsed), flush=True)
                summaries = re.findall(r'PASS ([0-9]+) / FAIL ([0-9]+)', out)
                p, f = map(int, summaries[-1]) if summaries else (0, 0)
                printed = len(re.findall(r'^FAIL:', out, re.MULTILINE))
                if printed > f:
                    print('  (%s printed %d FAIL lines but its summary counted %d)' % (path.name, printed, f))
                    f = printed
                if code != 0 and f == 0:
                    print('FAIL: %s exited %d without a counted failure' % (path.name, code))
                    f = 1
                if leaked:
                    print('FAIL: %s left %d temporary entries behind' % (path.name, leaked))
                    f += 1
                passed += p
                failed += f
                any_fail |= code != 0 or f > 0
    left = canaries() - before
    if left:
        print('FAIL: suite left %d temporary entries behind (home canaries)' % len(left))
        failed += 1
        any_fail = True
    print('Wall time: %.2f seconds (%d jobs)' % (time.monotonic() - started, jobs))
    print('PASS %d / FAIL %d' % (passed, failed))
    return int(any_fail)


if __name__ == '__main__':
    sys.exit(main())
