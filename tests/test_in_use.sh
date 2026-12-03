#!/bin/bash
# Real lsof catches wrong argv; doubles cover incomplete and timed-out answers.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
python3 -B - "$ROOT/plugins/routing-kit/lib" <<'PY'
import os, pathlib, shlex, shutil, subprocess, sys, tempfile, unittest
from unittest.mock import patch
sys.path.insert(0, sys.argv[1])
try:
    import in_use
except ImportError:
    raise AssertionError('the shared process queries are missing')

class ProcessChecks(unittest.TestCase):
    def test_incomplete_answers_keep(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = pathlib.Path(tmp, 'lsof')
            for body in ('exit 2', 'exit 0', 'echo nonsense',
                         'echo warning >&2; exit 1',
                         'echo "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME"; exit 0',
                         'echo "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME"; echo broken',
                         'sleep 2'):
                fake.write_text('#!/bin/sh\n' + body + '\n')
                fake.chmod(0o755)
                with patch.dict(os.environ, PATH=tmp + os.pathsep + os.environ['PATH']):
                    for query in (in_use.below, in_use.item):
                        self.assertEqual('unknown', query(tmp, .1)[0], body)
                    self.assertIsNone(in_use.working_folders(.1), body)

    def test_snapshot_must_parse_whole_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = pathlib.Path(tmp, 'lsof')
            for output, code, want in [('p123\nfcwd\nn/a\n', 0, ['/a']),
                                       ('p123\nfcwd\nn/a\n', 1, None),
                                       ('p123\nfcwd\nn/a\ngarbage\n', 0, None),
                                       ('p123\nfcwd\nn/proc/123/cwd (readlink: Permission denied)\n', 0, []),
                                       ('p123\nfcwd\nn/proc/456/cwd (readlink: Permission denied)\n', 0, None),
                                       ('p123\nfcwd\nn/proc/123/cwd (readlink: No such file or directory)\n', 0, None),
                                       ('p123\nfcwd\nn/proc/123/cwd (readlink: Permission denied) extra\n', 0, None),
                                       ('p123\nfcwd\nn/other (readlink: Permission denied)\n', 0, None),
                                       ('p123\nfcwd\nn/proc/123/cwd (readlink: Permission denied)\ngarbage\n', 0, None),
                                       ('p123\nfcwd\nn/proc/123/cwd (readlink: Permission denied)\np456\nfcwd\n', 0, None),
                                       ('p123\nfcwd\nn/proc/123/cwd (readlink: Permission denied)', 0, None),
                                       ('p123\nfcwd\nn/a\\nline\n', 0, None),
                                       ('p123\nfcwd\nn/a', 0, None),
                                       ('p123\nfcwd\n', 0, None)]:
                fake.write_text('#!/bin/sh\nprintf %s ' + shlex.quote(output) + '\nexit %d\n' % code)
                fake.chmod(0o755)
                with patch.dict(os.environ, PATH=tmp + os.pathsep + os.environ['PATH']):
                    self.assertEqual(want, in_use.working_folders(2))

    def test_github_snapshot_skips_only_unreadable_processes(self):
        # cwd stdout from ci-cwd-snapshot.txt (lsof 4.99.4, non-root runner).
        output = '''p1119
fcwd
n/proc/1119/cwd (readlink: Permission denied)
p1132
fcwd
n/proc/1132/cwd (readlink: Permission denied)
p1870
fcwd
n/
p1917
fcwd
n/
p1938
fcwd
n/home/runner/actions-runner/cached/2.338.2/bin
p2217
fcwd
n/home/runner/work/claude-routing-kit-staging/claude-routing-kit-staging
p2226
fcwd
n/home/runner/work/claude-routing-kit-staging/claude-routing-kit-staging
p2251
fcwd
n/home/runner/work/claude-routing-kit-staging/claude-routing-kit-staging
p2252
fcwd
n/home/runner/work/claude-routing-kit-staging/claude-routing-kit-staging
'''
        want = ['/', '/', '/home/runner/actions-runner/cached/2.338.2/bin',
                '/home/runner/work/claude-routing-kit-staging/claude-routing-kit-staging',
                '/home/runner/work/claude-routing-kit-staging/claude-routing-kit-staging',
                '/home/runner/work/claude-routing-kit-staging/claude-routing-kit-staging',
                '/home/runner/work/claude-routing-kit-staging/claude-routing-kit-staging']
        with tempfile.TemporaryDirectory() as tmp:
            fake = pathlib.Path(tmp, 'lsof')
            fake.write_text('#!/bin/sh\nprintf %s ' + shlex.quote(output) + '\n')
            fake.chmod(0o755)
            self.assertEqual(want, in_use.working_folders(2, executable=str(fake)))

    def test_real_five_cases(self):
        binary = shutil.which('lsof') or ('/usr/sbin/lsof' if os.path.exists('/usr/sbin/lsof') else None)
        if not binary:
            print('SKIP: lsof absent; five real process cases cannot run')
            return
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp).resolve()
            tree = root / 'tree'; deep = tree / 'a' / 'b'; deep.mkdir(parents=True)
            held = deep / 'held'; held.write_text('held')
            for mode in ('file', 'cwd'):
                script = ('import time; f=open(%r); print("ready", flush=True); time.sleep(60)' % str(held)
                          if mode == 'file' else 'import time; print("ready", flush=True); time.sleep(60)')
                proc = subprocess.Popen([sys.executable, '-c', script], cwd=str(root if mode == 'file' else deep), stdout=subprocess.PIPE)
                try:
                    self.assertEqual(b'ready\n', proc.stdout.readline())
                    state, why = in_use.below(str(tree), 10)
                    self.assertEqual('busy', state, why)
                    self.assertIn('pid %d' % proc.pid, why)
                    self.assertIn('a process still has its working directory or an open file in it:', why)
                    self.assertEqual('idle' if mode == 'file' else 'busy', in_use.item(str(deep), 10)[0])
                    if mode == 'file':
                        self.assertEqual('busy', in_use.below(str(held), 10)[0])
                        self.assertEqual('busy', in_use.item(str(held), 10)[0])
                    folders = in_use.working_folders(10)
                    self.assertIsNotNone(folders, 'readable current-user working folders must parse')
                    self.assertIn(str(root if mode == 'file' else deep), folders)
                finally:
                    proc.terminate(); proc.wait(); proc.stdout.close()
            empty = root / 'empty'; empty.mkdir()
            self.assertEqual(('idle', ''), in_use.below(str(empty), 10))
            self.assertEqual(('idle', ''), in_use.item(str(empty), 10))
            self.assertEqual('unknown', in_use.below(str(root / 'missing'), 10)[0])
            self.assertEqual('unknown', in_use.item(str(root / 'missing'), 10)[0])
            closed = tree / 'closed'; closed.mkdir(); closed.chmod(0)
            try:
                # Root can read mode-000 folders: run this one as nobody in root containers.
                if os.geteuid() == 0:
                    import pwd
                    nobody = pwd.getpwnam('nobody')
                    os.chmod(tmp, 0o755)
                    script = 'import sys; sys.path.insert(0, %r); import in_use; assert in_use.below(%r, 10)[0] == "unknown"' % (sys.argv[1], str(tree))
                    result = subprocess.run([sys.executable, '-B', '-c', script], user=nobody.pw_uid, group=nobody.pw_gid)
                    self.assertEqual(0, result.returncode)
                else:
                    self.assertEqual('unknown', in_use.below(str(tree), 10)[0])
            finally:
                closed.chmod(0o755)

suite = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(ProcessChecks))
print('PASS %d / FAIL %d' % (suite.testsRun - len(suite.failures) - len(suite.errors), len(suite.failures) + len(suite.errors)))
sys.exit(not suite.wasSuccessful())
PY
