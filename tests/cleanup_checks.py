"""Sweep only abandoned, identified fixtures; unknown always keeps them."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import suite_cleanup as cleanup


class CleanupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name).resolve()
        self.now = time.time() + 86410

    def test_narrow_legacy_home_sweep_with_real_lsof(self):
        idle = self.home / 'rk-test.aB012Z'
        busy = self.home / 'rk-test.aB013Z'
        recent = self.home / 'rk-test.aB014Z'
        wrong = self.home / 'rk-test.too-long'
        target = self.home / 'valuable'
        for folder in [idle, busy, recent, wrong, target]:
            folder.mkdir()
        os.utime(recent, (self.now, self.now))
        link = self.home / 'rk-test.aB015Z'
        link.symlink_to(target, target_is_directory=True)
        child = subprocess.Popen([sys.executable, '-c',
                                  'import sys,time; f=open(sys.argv[1],"w"); print("ready",flush=True); time.sleep(30)',
                                  str(busy / 'held')], stdout=subprocess.PIPE, text=True)
        self.addCleanup(lambda: child.poll() is None and child.kill())
        self.assertEqual(child.stdout.readline().strip(), 'ready')
        try:
            cleanup.sweep_home(self.home, now=self.now)
            self.assertFalse(idle.exists(), 'real lsof must establish idle')
            for folder in [busy, recent, wrong, target, link]:
                self.assertTrue(folder.exists(), str(folder))
        finally:
            child.terminate()
            child.wait(timeout=5)
            child.stdout.close()

    def test_unknown_and_foreign_owner_keep(self):
        folder = self.home / 'rk-test.aB012Z'
        folder.mkdir()
        with patch.object(cleanup.in_use, 'below', return_value=('unknown', 'incomplete')):
            cleanup.sweep_home(self.home, now=self.now)
        self.assertTrue(folder.exists())
        with patch.object(cleanup.os, 'getuid', return_value=os.getuid()+1):
            cleanup.sweep_home(self.home, now=self.now)
        self.assertTrue(folder.exists())

    def test_empty_xdg_cache_uses_home_default(self):
        with patch.dict(os.environ, HOME=str(self.home), XDG_CACHE_HOME=''):
            with patch.object(cleanup.sys, 'platform', 'linux'):
                self.assertEqual(cleanup.cache_root(), self.home / '.cache/routing-kit-tests')

    def test_unreadable_listing_keeps_everything(self):
        folder = self.home / 'rk-test.aB012Z'
        folder.mkdir()
        with patch.object(cleanup.os, 'listdir', side_effect=PermissionError('changed permissions')):
            cleanup.sweep_home(self.home, now=self.now)
        self.assertTrue(folder.exists())

    def test_cache_requires_dead_owner(self):
        live = self.home / 'run-live'
        dead = self.home / 'run-dead'
        malformed = self.home / 'run-malformed'
        for folder in [live, dead, malformed]:
            folder.mkdir()
        (live / 'owner.pid').write_text(str(os.getpid()))
        # A real child that exited supplies a pid known to have existed.
        child = subprocess.Popen(['/bin/sh', '-c', 'exit 0'])
        child.wait()
        (dead / 'owner.pid').write_text(str(child.pid))
        (malformed / 'owner.pid').write_text('bad')
        cleanup.sweep_cache(self.home)
        self.assertFalse(dead.exists())
        self.assertTrue(live.exists())
        self.assertTrue(malformed.exists())

    def test_cache_missing_owner_symlink_and_unknown_keep(self):
        folder = self.home / 'run-missing'
        folder.mkdir()
        target = self.home / 'valuable'
        target.mkdir()
        (self.home / 'run-link').symlink_to(target)
        cleanup.sweep_cache(self.home)
        self.assertTrue(folder.exists())
        self.assertTrue(target.exists())
        (folder / 'owner.pid').write_text('999999999')
        with patch.object(cleanup.in_use, 'below', return_value=('unknown', 'timed out')):
            cleanup.sweep_cache(self.home)
        self.assertTrue(folder.exists())


if __name__ == '__main__':
    unittest.main()
