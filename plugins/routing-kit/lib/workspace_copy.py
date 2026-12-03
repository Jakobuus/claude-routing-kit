#!/usr/bin/env python3
"""Independent copies of kit-owned trees, using macOS clonefile when available, plain copy otherwise.

copy_file(src_fd, dst_dir_fd, dst_name, *, max_bytes) requires the caller's checked size and
returns 'cloned' or 'copied'. copy_tree(src, dst) copies the pristine git tree. Staging uses
the bounded file adapter. Neither is a route for source checkout files; those come through git."""
import ctypes
import errno
import os
import shutil
import stat
import sys


CLONE_NOFOLLOW = 0x0001


def _clone_call(name, argtypes, *args):
    # This hook only selects the slower, ordinary-copy adapter.
    if os.environ.get('KIT_TEST_WORKSPACE_COPY_PLAIN') == '1' or sys.platform != 'darwin':
        raise OSError(errno.ENOTSUP, 'clone unavailable')
    try:
        call = getattr(ctypes.CDLL(None, use_errno=True), name)
    except AttributeError:
        raise OSError(errno.ENOTSUP, 'clone unavailable') from None
    call.argtypes = argtypes
    call.restype = ctypes.c_int
    if call(*args) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def _clone_file(src_fd, dst_dir_fd, dst_name):
    _clone_call('fclonefileat', [ctypes.c_int, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32],
                src_fd, dst_dir_fd, os.fsencode(dst_name), CLONE_NOFOLLOW)


def _clone_tree(src, dst):
    _clone_call('clonefile', [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32],
                os.fsencode(src), os.fsencode(dst), CLONE_NOFOLLOW)


def copy_file(src_fd, dst_dir_fd, dst_name, *, max_bytes):
    """Copy the checked descriptor, never reopening its path or changing its offset.

    MAX_BYTES is the caller's checked size. Plain copies stop there; a clone
    larger than that bound is refused before the staging walk proceeds.
    """
    source = os.fstat(src_fd)
    try:
        _clone_file(src_fd, dst_dir_fd, dst_name)
        method = 'cloned'
    except OSError:
        target = os.open(dst_name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                         0o600, dir_fd=dst_dir_fd)
        try:
            offset = 0
            while offset < max_bytes:
                data = os.pread(src_fd, min(max_bytes - offset, 1024 * 1024), offset)
                if not data:
                    break
                view = memoryview(data)
                while view:
                    written = os.write(target, view)
                    if written <= 0:
                        raise OSError(errno.EIO, 'copy made no progress')
                    view = view[written:]
                offset += len(data)
            os.fchmod(target, stat.S_IMODE(source.st_mode))
        finally:
            os.close(target)
        return 'copied'
    # fclonefileat copies mode bits too; explicitly keep the same mode policy as plain copies.
    target = os.open(dst_name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dst_dir_fd)
    try:
        if os.fstat(target).st_size > max_bytes:
            raise OSError(errno.EFBIG, 'file grew past its checked size')
        os.fchmod(target, stat.S_IMODE(source.st_mode))
    finally:
        os.close(target)
    return method


def copy_tree(src, dst):
    """Copy a tree to a new name, keeping symlinks as symlinks."""
    try:
        _clone_tree(src, dst)
        return 'cloned'
    except OSError:
        shutil.copytree(src, dst, symlinks=True)
        return 'copied'


def main():
    if len(sys.argv) != 4 or sys.argv[1] != 'tree':
        print('usage: workspace_copy.py tree SRC DST', file=sys.stderr)
        return 2
    try:
        copy_tree(sys.argv[2], sys.argv[3])
    except (OSError, shutil.Error) as error:
        print('workspace copy failed: %s' % error, file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
