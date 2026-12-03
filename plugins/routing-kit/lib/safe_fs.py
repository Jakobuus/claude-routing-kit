"""Descriptor based filesystem operations. Standard library only; no kit imports.

Use delete_sealed(parent_fd, name, seal, skipped) for proven copies, delete_disposable for
explicit prune, scratch and kit temps. Both share one walk: links are never followed, device
and Linux mount ids refuse mounts. Skips bind folder identity, exempting only their contents.
Scratch keeps its permission policy and mount hook. Unopenable folders stay; on macOS a
mode-000 folder cannot safely be opened, and the refusal names the folder and mode.
"""
import errno
import hashlib
import os
import stat
import sys

sys.dont_write_bytecode = True
NOFOLLOW_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


class Error(OSError):
    """A tree changed or a deletion reached another filesystem."""

    def __init__(self, code, message, where):
        super().__init__(code, message, where)
        self.where = where


def open_dir(path):
    """Open a resolved absolute folder one component at a time, following no links."""
    fd = os.open('/', os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        for comp in path.split('/'):
            if comp:
                nfd = os.open(comp, NOFOLLOW_DIR, dir_fd=fd)
                os.close(fd)
                fd = nfd
    except BaseException:
        os.close(fd)
        raise
    return fd


def rename_noreplace(src, dst, src_dir_fd, dst_dir_fd):
    """Atomically move SRC to an unoccupied DST. Refuse if the OS cannot guarantee this."""
    call = _noreplace_call()
    if call is not None:
        import ctypes
        if call(src_dir_fd, os.fsencode(src), dst_dir_fd, os.fsencode(dst)) == 0:
            return
        code = ctypes.get_errno()
        if code not in (errno.ENOSYS, errno.EINVAL, errno.ENOTSUP):
            raise OSError(code, os.strerror(code), dst)
    raise OSError(errno.ENOTSUP, 'atomic no-replace rename is not available', dst)


_NOREPLACE = []


def _noreplace_call():
    """The native no-replace rename (macOS RENAME_EXCL, Linux RENAME_NOREPLACE), or None."""
    if not _NOREPLACE:
        found = None
        try:
            import ctypes
            libc = ctypes.CDLL(None, use_errno=True)
            for name, flag in (('renameatx_np', 0x4), ('renameat2', 0x1)):   # RENAME_EXCL, RENAME_NOREPLACE
                function = getattr(libc, name, None)
                if function is not None:
                    function.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
                    function.restype = ctypes.c_int
                    found = lambda a, b, c, d, function=function, flag=flag: function(a, b, c, d, flag)
                    break
        except (ImportError, OSError, AttributeError):
            found = None
        _NOREPLACE.append(found)
    return _NOREPLACE[0]


def same(fd, seen):
    """Whether FD (or a stat) is the folder SEEN; no prior look permits any folder."""
    if seen is None:
        return True
    st = os.fstat(fd) if isinstance(fd, int) else fd
    return stat.S_ISDIR(st.st_mode) and (st.st_dev, st.st_ino) == (seen.st_dev, seen.st_ino)


def open_unreadable(parent_fd, name, seen=None):
    """Open an unreadable folder for search, check identity, then grant owner access.

    O_SEARCH needs search permission on macOS; Linux O_PATH uses the kernel's /proc/self/fd name.
    Never change mode by the caller's name, which could have been replaced.
    Where no such descriptor is available, keep the folder and raise."""
    closed = PermissionError(errno.EACCES, 'cannot open folder %s by descriptor (mode %03o); keeping it because changing its mode by name could touch a replacement' % (name, stat.S_IMODE(os.stat(name, dir_fd=parent_fd, follow_symlinks=False).st_mode)), name)
    if hasattr(os, 'O_SEARCH'):
        how = os.O_SEARCH
    elif hasattr(os, 'O_PATH'):
        how = os.O_PATH
    else:
        raise closed
    try:
        handle = os.open(name, how | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
    except FileNotFoundError:
        raise
    except OSError:
        raise closed
    try:
        if not same(handle, seen):
            raise changed_error(name)
        try:
            mode = stat.S_IMODE(os.fstat(handle).st_mode) | 0o700
            if how == getattr(os, 'O_SEARCH', None):
                os.fchmod(handle, mode)
            else:
                os.chmod('/proc/self/fd/%d' % handle, mode)
            return os.open('.', NOFOLLOW_DIR, dir_fd=handle)
        except OSError:
            raise closed
    finally:
        os.close(handle)


def open_to_delete(parent_fd, name, seen=None, *, _scratch=False):
    """Open without following links, check SEEN, and grant owner access by descriptor.

    Scratch keeps unreadable folders and propagates chmod errors, as before.
    """
    try:
        fd = os.open(name, NOFOLLOW_DIR, dir_fd=parent_fd)
    except PermissionError:
        if _scratch:
            raise
        fd = open_unreadable(parent_fd, name, seen)
    try:
        if not same(fd, seen):
            raise changed_error(name)
        try:
            make_writable(fd, owned_only=_scratch)
        except OSError:
            if _scratch:
                raise
        return fd
    except BaseException:
        os.close(fd)
        raise


def other_device(st, top_dev):
    """Whether an entry crosses a filesystem; named so tests can simulate a mount."""
    return st.st_dev != top_dev


def check_mount(fd, parent_fd, rel):
    """Linux bind mounts can share a device number; compare descriptor mount ids too."""
    if not sys.platform.startswith('linux'):
        return
    def mount_id(handle):
        with open('/proc/self/fdinfo/%d' % handle, encoding='ascii') as info:
            for line in info:
                if line.startswith('mnt_id:'):
                    return int(line.split(':', 1)[1])
        raise mount_error(rel)  # cannot tell: keep
    if mount_id(fd) != mount_id(parent_fd):
        raise mount_error(rel)


def mount_error(rel):
    return Error(errno.EXDEV, 'a folder in it is on another file system (a mount point), which is never entered or deleted (%s)' % rel, rel)


def changed_error(rel):
    return Error(errno.ESTALE, 'it changed after it was checked (%s)' % rel, rel)


def mark(st):
    """Kind, mode, identity, size and times: a write cannot reset its change time."""
    return (st.st_mode, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def folder_identity(st):
    """The binding of a skipped path: kind, device and inode, without mutable metadata."""
    return (stat.S_IFMT(st.st_mode), st.st_dev, st.st_ino)


def _skips(skipped):
    skipped = {} if skipped is None else skipped
    for rel, identity in skipped.items():
        if (not rel or rel.startswith('/') or any(p in ('', '.', '..', '.git') for p in rel.split('/'))
                or not isinstance(identity, tuple) or len(identity) != 3 or identity[0] != stat.S_IFDIR):
            raise changed_error(rel)
    return skipped


def folder_seal(entries, rel='.', skipped=None):
    """Hash of a listing, equal exactly when all names and marks are equal."""
    skipped = {} if skipped is None else skipped
    listed = []
    for name, st in entries.items():
        below = name if rel == '.' else rel + '/' + name
        if below in skipped:
            identity = folder_identity(st)
            if identity != skipped[below]:
                raise changed_error(below)
            listed.append((name, identity))
        else:
            listed.append((name, mark(st)))
    listed.sort()
    return hashlib.sha256(repr(listed).encode('utf-8', 'surrogateescape')).digest()


def _seal(fd, entries, rel='.', skipped=None):
    """Bind a folder's listing to its device and inode, including the root."""
    st = os.fstat(fd)
    return (st.st_dev, st.st_ino, folder_seal(entries, rel, skipped))


def read_folder(fd, missing_ok=False):
    """Read names and stats by descriptor; never follow links."""
    entries = {}
    for entry in os.listdir(fd):
        try:
            entries[entry] = os.lstat(entry, dir_fd=fd)
        except FileNotFoundError:
            if not missing_ok:
                raise
    return entries


def tree_seals(parent_fd, name, skipped=None):
    """Each relative folder (root: '.') maps to (device, inode, listing hash).

    Read only: follow no links, change no mode, and refuse another filesystem."""
    skipped = _skips(skipped)
    seals = {}
    found_skips = set()

    def walk(fd, rel, top_dev):
        entries = read_folder(fd)
        seals[rel] = _seal(fd, entries, rel, skipped)
        found_skips.update(entry if rel == '.' else rel + '/' + entry
                           for entry in entries if (entry if rel == '.' else rel + '/' + entry) in skipped)
        for entry, st in sorted(entries.items()):
            if not stat.S_ISDIR(st.st_mode):
                continue
            below = entry if rel == '.' else rel + '/' + entry
            if other_device(st, top_dev):
                raise mount_error(below)
            sub = os.open(entry, NOFOLLOW_DIR, dir_fd=fd)
            try:
                if not same(sub, st):
                    raise changed_error(below)
                check_mount(sub, fd, below)
                if below not in skipped:
                    walk(sub, below, top_dev)
            finally:
                os.close(sub)

    fd = os.open(name, NOFOLLOW_DIR, dir_fd=parent_fd)
    try:
        top = os.fstat(fd)
        walk(fd, '.', top.st_dev)
        if found_skips != set(skipped):
            raise changed_error(sorted(set(skipped) - found_skips)[0])
    finally:
        os.close(fd)
    return seals


def first_difference(one, other):
    """The first folder (relative) whose seal differs between two tree_seals, or None when they are equal."""
    for rel in sorted(set(one) | set(other)):
        if one.get(rel) != other.get(rel):
            return rel
    return None


def dev_of(st, name, mount_name=''):
    """The scratch mount test hook changes only the named folder's device."""
    return st.st_dev + 1 if name and name == mount_name else st.st_dev


def make_writable(fd, owned_only=True):
    """Grant owner access through FD only. Scratch requires ownership and propagates errors."""
    st = os.fstat(fd)
    if stat.S_ISDIR(st.st_mode) and (not owned_only or st.st_uid == os.getuid()) and (st.st_mode & 0o700) != 0o700:
        os.fchmod(fd, stat.S_IMODE(st.st_mode) | 0o700)


def delete_sealed(parent_fd, name, seal, skipped=None):
    """Delete only what SEAL saw, refusing a missing or foreign seal before mutation."""
    skipped = _skips(skipped)
    seen = os.lstat(name, dir_fd=parent_fd)
    root = seal.get('.') if isinstance(seal, dict) else None
    if not isinstance(root, tuple) or len(root) != 3 or root[:2] != (seen.st_dev, seen.st_ino):
        raise changed_error(name)
    _delete(parent_fd, name, False, seal, None, seen, skipped)


def delete_disposable(parent_fd, name, missing_ok=False, *, _scratch=None):
    """Delete without a proof; optionally ignore missing entries.

    _scratch selects scratch's permission policy and its test mount name
    (empty outside test mode), preserving that adapter's existing behavior."""
    _delete(parent_fd, name, missing_ok, None, _scratch)


def _delete(parent_fd, name, missing_ok, expect, scratch, seen=None, skipped=None):
    try:
        fd = open_to_delete(parent_fd, name, seen, _scratch=scratch is not None)
    except FileNotFoundError:
        if missing_ok:
            return
        raise
    except PermissionError as closed:
        if expect is not None or scratch is not None:
            raise
        try:
            os.rmdir(name, dir_fd=parent_fd)
        except OSError:
            raise closed
        return
    try:
        top = os.fstat(fd)
        if scratch is None and other_device(top, os.fstat(parent_fd).st_dev):
            raise mount_error(name)
        check_mount(fd, parent_fd, name)
        _empty(fd, '.', top.st_dev, missing_ok, expect, scratch, skipped)
    finally:
        os.close(fd)
    try:
        os.rmdir(name, dir_fd=parent_fd)
    except FileNotFoundError:
        if not missing_ok:
            raise


def _empty(fd, rel, top_dev, missing_ok, expect, scratch, skipped=None):
    """Delete everything in the open folder FD (REL: its path below the folder being deleted)."""
    entries = read_folder(fd, missing_ok)
    if expect is not None and expect.get(rel) != _seal(fd, entries, rel, skipped):
        raise changed_error(rel)
    for entry, seen in entries.items():
        below = entry if rel == '.' else rel + '/' + entry
        try:
            exempt = skipped is not None and below in skipped
            current = os.lstat(entry, dir_fd=fd)
            if exempt:
                if folder_identity(current) != skipped[below]:
                    raise changed_error(below)
            elif expect is not None and mark(current) != mark(seen):
                raise changed_error(below)
            if not stat.S_ISDIR(seen.st_mode):
                os.unlink(entry, dir_fd=fd)
                continue
            mounted = other_device(seen, top_dev) if scratch is None else dev_of(seen, entry, scratch) != top_dev
            if mounted:
                raise mount_error(below)
            if expect is not None and below not in expect and not exempt:
                raise changed_error(below)
            try:
                sub = open_to_delete(fd, entry, seen, _scratch=scratch is not None)   # the folder that was looked at, or nothing
            except PermissionError as closed:
                if expect is not None or scratch is not None:
                    raise
                try:
                    os.rmdir(entry, dir_fd=fd)   # it cannot be opened; when it is empty it needs no opening
                except OSError:
                    raise closed
                continue
            try:
                check_mount(sub, fd, below)
                _empty(sub, below, top_dev, missing_ok or exempt, None if exempt else expect, scratch, skipped)
            finally:
                os.close(sub)
            if folder_identity(os.lstat(entry, dir_fd=fd)) != folder_identity(seen):
                raise changed_error(below)
            os.rmdir(entry, dir_fd=fd)
        except FileNotFoundError:
            if not missing_ok:
                raise

