"""Drive the real runner against tiny, isolated suites."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parent


class RunnerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.tests = self.root / 'tests'
        self.tests.mkdir()
        for name in ['run', 'suite.py', 'suite_cleanup.py', 'timeout.py']:
            if (SOURCE / name).exists():
                shutil.copy2(SOURCE / name, self.tests / name)
        (self.root / 'plugins').symlink_to(SOURCE.parent / 'plugins', target_is_directory=True)
        self.home = self.root / 'home'
        self.home.mkdir()
        self.env = dict(os.environ, HOME=str(self.home), RK_TEST_JOBS='2')

    def script(self, name, body):
        (self.tests / ('test_' + name + '.sh')).write_text(body)

    def run_suite(self, jobs='2'):
        self.env['RK_TEST_JOBS'] = jobs
        return subprocess.run(['/bin/bash', str(self.tests / 'run')], env=self.env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, timeout=25)

    def test_parallel_private_and_ordered(self):
        # A rendezvous proves overlap without a speed target; a sequential runner fails.
        for name, other in [('a', 'b'), ('b', 'a')]:
            self.script(name, '''
[ "$RK_TESTS_PRIVATE_TMP" = 1 ] || exit 2
[ -z "$(ls -A "$TMPDIR")" ] || exit 3
printf '%s' "$TMPDIR" > "$HOME/TMP_NAME"
touch "$HOME/NAME"
i=0
while [ ! -f "$HOME/OTHER" ] && [ "$i" -lt 500 ]; do sleep .02; i=$((i+1)); done
[ -f "$HOME/OTHER" ] || { echo 'FAIL: no overlap'; exit 4; }
echo NAME-start
sleep .05
echo NAME-end
echo 'PASS 1 / FAIL 0'
'''.replace('TMP_NAME', 'tmp_' + name).replace('NAME', name).replace('OTHER', other))
        # Output must stay alphabetical even when submission order differs.
        b_file = self.tests / 'test_b.sh'
        b_file.write_text(b_file.read_text() + '# padding for the larger file\n' * 100)
        result = self.run_suite()
        self.assertEqual(result.returncode, 0, result.stdout)
        a = (self.home / 'tmp_a').read_text()
        b = (self.home / 'tmp_b').read_text()
        self.assertNotEqual(a, b)
        self.assertFalse(Path(a).exists())
        self.assertFalse(Path(b).exists())
        self.assertLess(result.stdout.index('a-end'), result.stdout.index('b-start'))
        self.assertIn('Wall time:', result.stdout)
        self.assertEqual(result.stdout.splitlines()[-1], 'PASS 2 / FAIL 0')

    def test_runs_from_checkout_root(self):
        # Real git ignores root-level patch paths when run from the tests subfolder.
        subprocess.run(['git', 'init', '-q', str(self.root)], check=True)
        (self.home / 'change.patch').write_text(
            'diff --git a/work.txt b/work.txt\nnew file mode 100644\n'
            '--- /dev/null\n+++ b/work.txt\n@@ -0,0 +1 @@\n+work\n')
        self.script('a', '\n'.join([
            'out=$(git apply --numstat "$HOME/change.patch")',
            '[ "$out" = "$(printf "1\\t0\\twork.txt")" ] || { echo "FAIL: root patch paths ignored"; exit 4; }',
            'echo "PASS 1 / FAIL 0"', '']))
        result = self.run_suite()
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_exit_status(self):
        self.script('a', "echo 'PASS 1 / FAIL 0'; exit 7\n")
        result = self.run_suite()
        self.assertEqual(result.returncode, 1, result.stdout)

    def test_printed_fail(self):
        self.script('a', "(echo 'FAIL: in subshell'); echo 'PASS 2 / FAIL 0'\n")
        result = self.run_suite()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(result.stdout.splitlines()[-1], 'PASS 2 / FAIL 1')

    def test_any_temp_entry_is_a_leak(self):
        self.script('a', "touch \"$TMPDIR/ordinary-file\"; echo 'PASS 1 / FAIL 0'\n")
        result = self.run_suite()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('test_a.sh left 1 temporary entries behind', result.stdout)
        self.assertEqual(result.stdout.splitlines()[-1], 'PASS 1 / FAIL 1')

    def test_readonly_leak_is_removed(self):
        self.script('a', 'printf "%s" "$TMPDIR" > "$HOME/location"; '
                    'mkdir "$TMPDIR/closed"; touch "$TMPDIR/closed/file"; '
                    'chmod 500 "$TMPDIR/closed"; echo "PASS 1 / FAIL 0"\n')
        result = self.run_suite()
        private = Path((self.home / 'location').read_text())
        try:
            self.assertEqual(result.returncode, 1, result.stdout)
            self.assertFalse(private.exists(), 'private folder must be removed even for read-only leftovers')
        finally:
            if private.exists():
                (private / 'closed').chmod(0o700)
                shutil.rmtree(private)

    def test_home_canary_once_for_suite(self):
        self.script('a', "mkdir \"$HOME/.routing-kit-canary-new\"; echo 'PASS 1 / FAIL 0'\n")
        result = self.run_suite()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(result.stdout.count('suite left 1'), 1)
        self.assertNotIn('test_a.sh left', result.stdout)

    def test_serial(self):
        self.script('a', 'touch "$HOME/a"; echo "PASS 1 / FAIL 0"\n')
        self.script('b', '[ -e "$HOME/a" ] || exit 4; echo "PASS 1 / FAIL 0"\n')
        result = self.run_suite('1')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(result.stdout.splitlines()[-1], 'PASS 2 / FAIL 0')

    def test_directories_are_not_test_files(self):
        (self.tests / 'test_not_a_file.sh').mkdir()
        self.script('a', 'echo "PASS 1 / FAIL 0"\n')
        result = self.run_suite()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(result.stdout.splitlines()[-1], 'PASS 1 / FAIL 0')

    def test_invalid_jobs(self):
        self.script('a', 'exit 0\n')
        for jobs in ['0', '-1', 'no', '1.5']:
            self.assertNotEqual(self.run_suite(jobs).returncode, 0)


if __name__ == '__main__':
    unittest.main()
