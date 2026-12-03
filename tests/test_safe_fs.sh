#!/bin/bash
# The deletion boundary: a proof belongs to one root; disposable trees need no proof.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
python3 -I -B - "$ROOT/plugins/routing-kit/lib" <<'PY'
import contextlib
import io
import os
from pathlib import Path
import sys
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch
sys.path.insert(0, sys.argv[1])
import safe_fs
import scratch

class SafeFS(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(os.path.realpath(self.temp.name))
        self.fd = safe_fs.open_dir(str(self.root))
        self.addCleanup(os.close, self.fd)
        (self.root / 'tree').mkdir()
        (self.root / 'tree' / 'precious').write_text('keep')

    def test_locked_content_deleted_or_explicitly_kept(self):
        locked = self.root / 'tree' / 'locked'; locked.mkdir()
        (locked / 'held').write_text('precious'); locked.chmod(0)
        try:
            try:
                safe_fs.delete_disposable(self.fd, 'tree')
            except OSError as error:
                self.assertEqual('darwin', sys.platform)
                self.assertIn('mode 000', str(error))
                self.assertIn('descriptor', str(error))
                self.assertTrue(locked.exists())
                self.assertEqual(0, stat.S_IMODE(locked.stat().st_mode))
                locked.chmod(0o700)
                self.assertEqual('precious', (locked / 'held').read_text())
            else:
                self.assertFalse((self.root / 'tree').exists())
        finally:
            if locked.exists(): locked.chmod(0o700)

    def skipped_tree(self):
        deps = self.root / 'tree' / 'node_modules'
        deps.mkdir()
        (deps / 'old').write_text('old')
        st = deps.stat()
        return deps, {'node_modules': (stat.S_IFDIR, st.st_dev, st.st_ino)}

    def test_skipped_contents_do_not_change_seals_or_block_deletion(self):
        deps, skipped = self.skipped_tree()
        before = safe_fs.tree_seals(self.fd, 'tree', skipped)
        self.assertNotIn('node_modules', before)
        (deps / 'new').write_text('new')
        after = safe_fs.tree_seals(self.fd, 'tree', skipped)
        self.assertIsNone(safe_fs.first_difference(before, after))
        safe_fs.delete_sealed(self.fd, 'tree', after, skipped)
        self.assertFalse((self.root / 'tree').exists())

    def test_skipped_replacement_refuses_before_any_unlink(self):
        for replacement in ('folder', 'link'):
            with self.subTest(replacement=replacement):
                deps, skipped = self.skipped_tree()
                seal = safe_fs.tree_seals(self.fd, 'tree', skipped)
                deps.rename(self.root / 'old')
                if replacement == 'folder':
                    deps.mkdir()
                else:
                    deps.symlink_to(self.root / 'old', target_is_directory=True)
                with self.assertRaises(OSError):
                    safe_fs.delete_sealed(self.fd, 'tree', seal, skipped)
                self.assertEqual('keep', (self.root / 'tree' / 'precious').read_text())
                if replacement == 'folder':
                    deps.rmdir()
                else:
                    deps.unlink()
                (self.root / 'old' / 'old').unlink()
                (self.root / 'old').rmdir()

    def test_disappearing_file_inside_skipped_folder_does_not_stop_deletion(self):
        deps, skipped = self.skipped_tree()
        seal = safe_fs.tree_seals(self.fd, 'tree', skipped)
        real = safe_fs.read_folder
        def remove_file(fd, missing_ok=False):
            entries = real(fd, missing_ok)
            if os.fstat(fd).st_ino == deps.stat().st_ino and 'old' in entries:
                (deps / 'old').unlink()
            return entries
        with patch.object(safe_fs, 'read_folder', remove_file):
            safe_fs.delete_sealed(self.fd, 'tree', seal, skipped)
        self.assertFalse((self.root / 'tree').exists())

    @unittest.skipUnless(sys.platform.startswith('linux'), 'Linux bind mount')
    def test_same_inode_bind_mount_is_never_entered(self):
        deps, skipped = self.skipped_tree()
        seal = safe_fs.tree_seals(self.fd, 'tree', skipped)
        mounted = subprocess.run(['mount', '--bind', str(deps), str(deps)],
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if mounted.returncode:
            self.skipTest('bind mount requires CAP_SYS_ADMIN')
        try:
            with self.assertRaises(OSError):
                safe_fs.tree_seals(self.fd, 'tree', skipped)
            with self.assertRaises(OSError):
                safe_fs.delete_sealed(self.fd, 'tree', seal, skipped)
            self.assertEqual('old', (deps / 'old').read_text())
        finally:
            subprocess.run(['umount', str(deps)], check=True)

    def test_missing_skipped_path_refuses_the_first_seal(self):
        deps, skipped = self.skipped_tree()
        deps.rename(self.root / 'moved')
        with self.assertRaises(OSError):
            safe_fs.tree_seals(self.fd, 'tree', skipped)

    def test_git_directory_cannot_be_skipped(self):
        gitdir = self.root / 'tree' / '.git'
        gitdir.mkdir()
        st = gitdir.stat()
        with self.assertRaises(OSError):
            safe_fs.tree_seals(self.fd, 'tree', {'.git': (stat.S_IFDIR, st.st_dev, st.st_ino)})

    def refuses(self, seal):
        before = (self.root / 'tree').stat()
        with self.assertRaises(OSError):
            safe_fs.delete_sealed(self.fd, 'tree', seal)
        after = (self.root / 'tree').stat()
        self.assertEqual((before.st_mode, before.st_ctime_ns), (after.st_mode, after.st_ctime_ns))
        self.assertEqual('keep', (self.root / 'tree' / 'precious').read_text())

    def test_missing_seal_refuses_before_chmod(self):
        (self.root / 'tree').chmod(0o500)
        for missing in (None, {}):
            with self.subTest(seal=missing):
                self.refuses(missing)

    def test_foreign_seal_refuses_even_for_identical_empty_roots(self):
        (self.root / 'tree' / 'precious').unlink()
        (self.root / 'other').mkdir()
        seal = safe_fs.tree_seals(self.fd, 'other')
        (self.root / 'tree').chmod(0o500)
        before = (self.root / 'tree').stat()
        with self.assertRaises(OSError):
            safe_fs.delete_sealed(self.fd, 'tree', seal)
        after = (self.root / 'tree').stat()
        self.assertEqual((before.st_mode, before.st_ctime_ns), (after.st_mode, after.st_ctime_ns))
        self.assertTrue((self.root / 'tree').is_dir())

    def test_seal_device_is_part_of_root_identity(self):
        (self.root / 'tree').chmod(0o500)
        seal = safe_fs.tree_seals(self.fd, 'tree')
        dev, ino, listing = seal['.']
        seal['.'] = (dev + 1, ino, listing)
        self.refuses(seal)

    def test_new_entry_stops_sealed_deletion(self):
        seal = safe_fs.tree_seals(self.fd, 'tree')
        (self.root / 'tree' / 'new').write_text('new')
        self.refuses(seal)
        self.assertTrue((self.root / 'tree' / 'new').exists())

    def test_a_child_without_a_seal_is_kept_even_when_unreadable_and_empty(self):
        child = self.root / 'tree' / 'child'
        child.mkdir()
        child.chmod(0)
        # A seal with no proof of this child's contents must never authorize rmdir.
        fd = os.open(self.root / 'tree', safe_fs.NOFOLLOW_DIR)
        try:
            seal = {'.': safe_fs._seal(fd, safe_fs.read_folder(fd))}
        finally:
            os.close(fd)
        self.addCleanup(lambda: child.chmod(0o700) if child.exists() else None)
        with self.assertRaises(OSError):
            safe_fs.delete_sealed(self.fd, 'tree', seal)
        self.assertTrue(child.is_dir())

    def test_links_are_removed_without_following_for_both_deletions(self):
        for sealed in (False, True):
            (self.root / 'tree' / 'link').symlink_to(self.root)
            if sealed:
                safe_fs.delete_sealed(self.fd, 'tree', safe_fs.tree_seals(self.fd, 'tree'))
            else:
                safe_fs.delete_disposable(self.fd, 'tree')
            self.assertTrue(self.root.is_dir())
            self.assertFalse((self.root / 'tree').exists())
            (self.root / 'tree').mkdir()

    def test_missing_disposable_is_optional(self):
        safe_fs.delete_disposable(self.fd, 'absent', missing_ok=True)
        with self.assertRaises(FileNotFoundError):
            safe_fs.delete_disposable(self.fd, 'absent')

    def test_mount_is_never_entered(self):
        (self.root / 'tree' / 'mnt').mkdir()
        (self.root / 'tree' / 'mnt' / 'precious').write_text('mount')
        for sealed in (False, True):
            seal = safe_fs.tree_seals(self.fd, 'tree')
            with patch.object(safe_fs, 'other_device', side_effect=lambda st, top: st.st_ino == (self.root / 'tree' / 'mnt').stat().st_ino):
                with self.assertRaises(OSError):
                    if sealed:
                        safe_fs.delete_sealed(self.fd, 'tree', seal)
                    else:
                        safe_fs.delete_disposable(self.fd, 'tree')
            self.assertEqual('mount', (self.root / 'tree' / 'mnt' / 'precious').read_text())

    def test_scratch_mount_hook_keeps_message_and_tree(self):
        (self.root / 'tree' / 'mnt').mkdir()
        (self.root / 'tree' / 'mnt' / 'precious').write_text('mount')
        with patch.object(scratch, 'hook', return_value='mnt'):
            with self.assertRaises(safe_fs.Error) as caught:
                scratch.delete_disposable(self.fd, 'tree')
        self.assertEqual('mnt', caught.exception.where)
        self.assertTrue((self.root / 'tree' / 'mnt' / 'precious').exists())

    def test_put_back_does_not_replace_an_occupied_name(self):
        (self.root / 'hold').mkdir()
        hold = safe_fs.open_dir(str(self.root / 'hold'))
        self.addCleanup(os.close, hold)
        (self.root / 'hold' / 'held').mkdir()
        (self.root / 'hold' / 'held' / 'saved').write_text('saved')
        scratch.put_back(self.fd, 'tree', hold, 'held')
        self.assertEqual('keep', (self.root / 'tree' / 'precious').read_text())
        self.assertEqual('saved', next(self.root.glob('kept-*')).joinpath('saved').read_text())

    def test_put_back_preserves_an_empty_folder_that_arrived_after_the_look(self):
        (self.root / 'empty').mkdir()
        identity = (self.root / 'empty').stat().st_ino
        real_lstat = os.lstat
        def missed(name, *args, **kwargs):
            if name == 'empty' and kwargs.get('dir_fd') == self.fd:
                raise FileNotFoundError(name)
            return real_lstat(name, *args, **kwargs)
        with patch.object(os, 'lstat', side_effect=missed):
            scratch.put_back(self.fd, 'empty', self.fd, 'tree')
        self.assertEqual(identity, (self.root / 'empty').stat().st_ino)
        self.assertEqual([], list((self.root / 'empty').iterdir()))
        self.assertEqual('keep', next(self.root.glob('kept-*')).joinpath('precious').read_text())

    def test_put_back_without_atomic_rename_stays_and_reports_place(self):
        with patch.object(safe_fs, '_noreplace_call', return_value=None):
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                scratch.put_back(self.fd, 'free', self.fd, 'tree', 'holding-place')
        self.assertTrue((self.root / 'tree' / 'precious').exists())
        self.assertFalse((self.root / 'free').exists())
        self.assertIn('it is in holding-place', err.getvalue())

program = unittest.main(argv=['safe_fs'], verbosity=2, exit=False)
result = program.result
failed = len(result.failures) + len(result.errors)
print('PASS %d / FAIL %d' % (result.testsRun - failed, failed))
sys.exit(not result.wasSuccessful())
PY
