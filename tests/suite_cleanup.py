"""Narrow startup sweeps for disposable test fixtures. Unknown means keep."""
import os
from pathlib import Path
import re
import stat
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'plugins/routing-kit/lib'))
import in_use
import safe_fs


def cache_root():
    if sys.platform == 'darwin':
        base = Path.home() / 'Library/Caches'
    else:
        base = Path(os.environ.get('XDG_CACHE_HOME') or str(Path.home() / '.cache'))
    return base / 'routing-kit-tests'


def _sweep(root, eligible):
    try:
        # Resolve standard system aliases (/var -> /private/var), but refuse a root symlink.
        if root.is_symlink():
            return
        parent = safe_fs.open_dir(str(root.resolve()))
    except OSError:
        return
    try:
        try:
            names = os.listdir(parent)
        except OSError:
            return
        for name in names:
            try:
                seen = os.stat(name, dir_fd=parent, follow_symlinks=False)
                if not stat.S_ISDIR(seen.st_mode) or seen.st_uid != os.getuid():
                    continue
                path = root / name
                if not eligible(path, seen):
                    continue
                if in_use.below(path, timeout=3)[0] != 'idle':
                    continue
                current = os.stat(name, dir_fd=parent, follow_symlinks=False)
                if (seen.st_dev, seen.st_ino, seen.st_mtime_ns, seen.st_ctime_ns) != (
                        current.st_dev, current.st_ino, current.st_mtime_ns, current.st_ctime_ns):
                    continue
                safe_fs.delete_disposable(parent, name)
            except (OSError, ValueError):
                continue
    finally:
        os.close(parent)


def sweep_home(home=None, now=None):
    home = Path.home() if home is None else Path(home)
    now = time.time() if now is None else now
    _sweep(home, lambda path, seen: re.fullmatch(r'rk-test\.[a-zA-Z0-9]{6}', path.name) is not None
           and now - max(seen.st_mtime, seen.st_ctime) > 86400)


def _dead_owner(path, seen):
    if not path.name.startswith('run-'):
        return False
    try:
        fd = os.open(str(path / 'owner.pid'), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd) as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size > 32:
                return False
            value = stream.read(32).strip()
        if not value.isascii() or not value.isdigit() or int(value) <= 1:
            return False
        os.kill(int(value), 0)
    except ProcessLookupError:
        return True
    except (OSError, ValueError):
        return False
    return False


def sweep_cache(root=None):
    _sweep(cache_root() if root is None else Path(root), _dead_owner)


if __name__ == '__main__':
    sweep_cache()
    sweep_home()
