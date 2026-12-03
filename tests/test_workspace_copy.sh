#!/bin/bash
# Real clone syscalls on macOS; the same contract on Linux and forced fallback.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
unit_count=$("${PYTHON_TEST:-python3}" -I -B - "$ROOT" <<'PY'
import errno
import os
import pathlib
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
sys.path.insert(0, sys.argv[1] + '/plugins/routing-kit/lib')
try:
    import workspace_copy as wc
except ImportError:
    raise AssertionError('workspace_copy interface is missing')

class Copies(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = pathlib.Path(self.tmp.name)
        self.src = self.root / 'source'
        self.src.write_bytes(b'checked descriptor\0\xff')
        self.src.chmod(0o751)

    def file_copy(self, expected):
        fd = os.open(str(self.src), os.O_RDONLY)
        directory = os.open(str(self.root), os.O_RDONLY | os.O_DIRECTORY)
        try:
            # A pathname replacement must not change which file is copied; offset is irrelevant.
            self.src.rename(self.root / 'checked')
            self.src.write_bytes(b'replacement')
            os.lseek(fd, 5, os.SEEK_SET)
            self.assertEqual(wc.copy_file(fd, directory, 'dest', max_bytes=os.fstat(fd).st_size), expected)
            self.assertEqual(os.lseek(fd, 0, os.SEEK_CUR), 5)
        finally:
            os.close(fd); os.close(directory)
        dest = self.root / 'dest'
        self.assertEqual(dest.read_bytes(), b'checked descriptor\0\xff')
        self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o751)
        self.assertEqual(dest.stat().st_nlink, 1)
        (self.root / 'checked').write_bytes(b'overwritten')
        self.assertEqual(dest.read_bytes(), b'checked descriptor\0\xff')
        dest.write_bytes(b'destination write')
        self.assertEqual((self.root / 'checked').read_bytes(), b'overwritten')

    def test_real_descriptor_clone(self):
        self.file_copy('cloned' if sys.platform == 'darwin' and os.environ.get('KIT_TEST_WORKSPACE_COPY_PLAIN') != '1' else 'copied')

    def test_checked_size_bounds_plain_copy_after_growth(self):
        fd = os.open(str(self.src), os.O_RDONLY)
        directory = os.open(str(self.root), os.O_RDONLY | os.O_DIRECTORY)
        checked = self.src.stat().st_size
        with self.src.open('ab') as out:
            out.write(b'x' * 4096)
        try:
            with mock.patch.dict(os.environ, KIT_TEST_WORKSPACE_COPY_PLAIN='1'):
                wc.copy_file(fd, directory, 'dest', max_bytes=checked)
            self.assertEqual((self.root / 'dest').read_bytes(), b'checked descriptor\0\xff')
        finally:
            os.close(fd); os.close(directory)

    def test_real_clone_refuses_growth_past_checked_size(self):
        if sys.platform != 'darwin' or os.environ.get('KIT_TEST_WORKSPACE_COPY_PLAIN') == '1':
            self.skipTest('requires real macOS clone')
        fd = os.open(str(self.src), os.O_RDONLY)
        directory = os.open(str(self.root), os.O_RDONLY | os.O_DIRECTORY)
        try:
            # On macOS this exercises the actual clone syscall; Linux uses plain copy.
            with self.assertRaises(OSError) as stopped:
                wc.copy_file(fd, directory, 'dest', max_bytes=1)
            self.assertEqual(stopped.exception.errno, errno.EFBIG)
        finally:
            os.close(fd); os.close(directory)

    def test_mode_changed_after_open(self):
        fd = os.open(str(self.src), os.O_RDONLY)
        directory = os.open(str(self.root), os.O_RDONLY | os.O_DIRECTORY)
        try:
            self.src.chmod(0o000)
            wc.copy_file(fd, directory, 'dest', max_bytes=os.fstat(fd).st_size)
            self.assertEqual(stat.S_IMODE((self.root / 'dest').stat().st_mode), 0o000)
        finally:
            self.src.chmod(0o600)
            os.close(fd); os.close(directory)

    def test_forced_plain_descriptor(self):
        with mock.patch.dict(os.environ, KIT_TEST_WORKSPACE_COPY_PLAIN='1'):
            self.file_copy('copied')

    def test_cross_volume_descriptor_falls_back(self):
        with mock.patch.object(wc, '_clone_file', side_effect=OSError(errno.EXDEV, 'cross volume')):
            self.file_copy('copied')

    def tree_copy(self, expected):
        tree = self.root / 'wt' / '.git'
        tree.mkdir(parents=True)
        (tree / 'config').write_bytes(b'original git config')
        (tree / 'link').symlink_to('config')
        (tree / 'dangling').symlink_to('../missing')
        os.link(str(tree / 'config'), str(tree / 'hardlink'))
        dest = self.root / 'git.pristine'
        self.assertEqual(wc.copy_tree(str(tree), str(dest)), expected)
        self.assertEqual((dest / 'config').read_bytes(), b'original git config')
        self.assertEqual((dest / 'config').stat().st_nlink, 1)
        self.assertEqual((dest / 'hardlink').stat().st_nlink, 1)
        self.assertEqual(os.readlink(str(dest / 'link')), 'config')
        self.assertEqual(os.readlink(str(dest / 'dangling')), '../missing')
        (tree / 'config').write_bytes(b'agent rewrote git')
        self.assertEqual((dest / 'config').read_bytes(), b'original git config')

    def test_real_tree_clone_and_git_isolation(self):
        self.tree_copy('cloned' if sys.platform == 'darwin' and os.environ.get('KIT_TEST_WORKSPACE_COPY_PLAIN') != '1' else 'copied')

    def test_forced_plain_tree(self):
        with mock.patch.dict(os.environ, KIT_TEST_WORKSPACE_COPY_PLAIN='1'):
            self.tree_copy('copied')

    def test_cross_volume_tree_falls_back(self):
        with mock.patch.object(wc, '_clone_tree', side_effect=OSError(errno.EXDEV, 'cross volume')):
            self.tree_copy('copied')

    def test_tree_command(self):
        tree = self.root / 'tree'; tree.mkdir()
        (tree / 'data').write_bytes(b'command copy')
        subprocess.run([sys.executable, '-I', '-B', wc.__file__, 'tree', str(tree), str(self.root / 'dest')], check=True)
        self.assertEqual((self.root / 'dest' / 'data').read_bytes(), b'command copy')

    def snapshot(self, change, content=b'small'):
        # Run the real descriptor walk with a file that grows at the copy seam.
        export = pathlib.Path(sys.argv[1]) / 'plugins/routing-kit/lib/export.sh'
        code = export.read_text().split("<<'SNAPSHOT'\n", 1)[1].split('\nSNAPSHOT', 1)[0]
        source = self.root / 'wt'; source.mkdir()
        (source / 'file').write_bytes(content)
        skip = self.root / 'skip'; skip.write_bytes(b'')
        (self.root / 'wt-size.kb').write_text('1')
        argv = ['-', str(source), str(self.root / 'snapshot'), str(skip), str(self.root), str(pathlib.Path(wc.__file__).parent)]
        original = wc.copy_file
        def changed(fd, directory, name, *, max_bytes):
            original(fd, directory, name, max_bytes=max_bytes)
            change(directory, name)
        with mock.patch.object(sys, 'argv', argv), mock.patch.object(wc, 'copy_file', changed), mock.patch.dict(os.environ, ROUTING_KIT_MAX_GROWTH_MB='0'):
            with self.assertRaises(SystemExit) as stopped:
                try:
                    exec(compile(code, str(export), 'exec'), {})
                except ValueError as error:
                    self.fail('snapshot has no workspace_copy interface: %s' % error)
            self.assertEqual(stopped.exception.code, 4)

    def test_snapshot_refuses_over_budget_before_copy(self):
        self.snapshot(lambda directory, name: self.fail('over-budget file was copied'), b'x' * 1025)
        self.assertFalse((self.root / 'snapshot' / 'file').exists())

    def test_snapshot_charges_copied_size(self):
        def grow(directory, name):
            fd = os.open(name, os.O_WRONLY, dir_fd=directory)
            try:
                os.ftruncate(fd, 4096)
            finally:
                os.close(fd)
        # Initial file fits in one KiB; the copied file does not.
        # The copied file, rather than the pre-copy size, must be charged.
        self.snapshot(grow)

    def test_snapshot_refuses_growth_within_total_budget(self):
        def grow(directory, name):
            fd = os.open(name, os.O_WRONLY, dir_fd=directory)
            try:
                os.ftruncate(fd, 6)
            finally:
                os.close(fd)
        # A one-byte growth fits the global budget, but exceeds this file's checked size.
        self.snapshot(grow)

    def test_snapshot_refuses_unreadable_copied_size(self):
        self.snapshot(lambda directory, name: os.unlink(name, dir_fd=directory))

    def test_destination_not_overwritten(self):
        fd = os.open(str(self.src), os.O_RDONLY)
        directory = os.open(str(self.root), os.O_RDONLY | os.O_DIRECTORY)
        try:
            with self.assertRaises(FileExistsError):
                wc.copy_file(fd, directory, 'source', max_bytes=os.fstat(fd).st_size)
        finally:
            os.close(fd); os.close(directory)
        self.assertEqual(self.src.read_bytes(), b'checked descriptor\0\xff')

suite = unittest.defaultTestLoader.loadTestsFromTestCase(Copies)
result = unittest.TextTestRunner(verbosity=2).run(suite)
print(result.testsRun)
sys.exit(not result.wasSuccessful())
PY
)
# This uses real git: checkout includes only committed files; both adapters stage identical patches.
. "$ROOT/tests/lib.sh"
export ROUTING_KIT_HOME=$(mktmp)/home
. "$ROOT/plugins/routing-kit/lib/export.sh"
src=$(mktmp)
git -C "$src" init -q
git -C "$src" config user.name Test
git -C "$src" config user.email you@example.com
printf 'original\n' > "$src/file"
printf 'ignored\n' > "$src/.gitignore"
git -C "$src" add .
git -C "$src" commit -qm initial
printf 'source only\n' > "$src/ignored"
base=$(git -C "$src" rev-parse HEAD)
run=$(run_export "$src" copy)
[ ! -e "$run/wt/ignored" ] || fail 'export included uncommitted source file'
printf 'changed\n' > "$run/wt/file"
printf '\000\377binary' > "$run/wt/binary"
printf '#!/bin/sh\n' > "$run/wt/executable"
chmod +x "$run/wt/executable"
ln -s file "$run/wt/link"
run_build_patch_fresh "$run/wt" "$src" "$base" "$run/clone.patch"
export KIT_TEST_WORKSPACE_COPY_PLAIN=1
run_build_patch_fresh "$run/wt" "$src" "$base" "$run/plain.patch"
cmp "$run/clone.patch" "$run/plain.patch"
[ -s "$run/clone.patch" ]
# The pristine git copy remains readable after the workspace's git config is overwritten.
printf 'invalid\n' > "$run/wt/.git/config"
git --git-dir="$run/git.pristine" rev-parse HEAD > "$run/head"
assert_eq "$base" "$(cat "$run/head")" 'pristine git survives workspace writes'
echo "PASS $((PASS_COUNT + 2 + unit_count)) / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
