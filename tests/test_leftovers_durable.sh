#!/bin/bash
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
python3 -I -B - "$ROOT/plugins/routing-kit/lib" <<'PY'
import os, pathlib, subprocess, sys, tempfile, unittest
from unittest.mock import patch
sys.path.insert(0, sys.argv[1])
import workspace_files

class DurableSave(unittest.TestCase):
    def test_saved_files_bundle_listing_and_directories_flushed_before_return(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp).resolve()
            record = root / 'record'; record.mkdir()
            copy = root / 'copy'; copy.mkdir()
            (record / 'build.patch').write_bytes(b'')
            (copy / 'deep' / 'nested').mkdir(parents=True)
            (copy / 'deep' / 'nested' / 'held').write_bytes(b'precious')
            (copy / 'other').write_bytes(b'other')
            (copy / 'link').symlink_to('other')
            repo = root / 'repo'; repo.mkdir()
            def git(*args):
                subprocess.run(['git', '-C', str(repo)] + list(args), check=True,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            git('init', '-q')
            git('-c', 'user.name=Test', '-c', 'user.email=t@t', 'commit', '--allow-empty', '-qm', 'base')
            bundle = root / 'commits.bundle'; git('bundle', 'create', str(bundle), 'HEAD')
            events = []
            fsync, rename = os.fsync, os.rename
            def synced(fd):
                st = os.fstat(fd); events.append(('sync', (st.st_dev, st.st_ino)))
                fsync(fd)
            def renamed(*args, **kwargs):
                events.append(('rename', args[1])); return rename(*args, **kwargs)
            with patch.object(os, 'fsync', synced), patch.object(os, 'rename', renamed):
                self.assertEqual((3, 0), workspace_files.save_leftovers(str(record), str(copy), [], commits=(str(bundle), 1)))
            for relative in ('leftovers/deep/nested/held', 'leftovers/other', 'leftovers/deep/nested',
                             'leftovers/deep', 'leftovers', 'leftovers-commits.bundle', 'leftovers.txt', '.'):
                st = (record / relative).stat()
                self.assertIn(('sync', (st.st_dev, st.st_ino)), events, relative)
            st = record.stat()
            self.assertEqual(('sync', (st.st_dev, st.st_ino)), events[-1], 'record sync must follow publication')
            self.assertEqual(b'precious', (record / 'leftovers/deep/nested/held').read_bytes())
            self.assertTrue((record / 'leftovers/link').is_symlink())

    def test_flush_failure_never_reports_a_saved_copy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp); (root / 'record').mkdir(); (root / 'copy').mkdir()
            (root / 'record' / 'build.patch').write_bytes(b'')
            (root / 'copy' / 'held').write_text('precious')
            with patch.object(os, 'fsync', side_effect=OSError('disk flush failed')):
                with self.assertRaises(OSError):
                    workspace_files.save_leftovers(str(root / 'record'), str(root / 'copy'), [])
            self.assertEqual('precious', (root / 'copy' / 'held').read_text())

suite = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(DurableSave))
f = len(suite.failures) + len(suite.errors)
print('PASS %d / FAIL %d' % (suite.testsRun-f, f))
sys.exit(not suite.wasSuccessful())
PY
