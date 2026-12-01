#!/usr/bin/env python3
"""with_lock.py LOCKFILE -- COMMAND [ARGS...]: run COMMAND while holding an exclusive lock.

The lock is an flock on LOCKFILE, held by the kernel: it goes away when the last process holding the
file open exits, however it exits (even kill -9), so there is no age rule and no stale-lock takeover.

  - LOCKFILE is created if missing, as a regular file. A link, folder or anything else there is refused
    (exit 73): the file is opened with O_NOFOLLOW and checked with fstat.
  - Held by someone else: prints nothing, runs nothing, exits 75.
  - Otherwise COMMAND runs as a child with this process's stdin, stdout, stderr and environment, and
    with the locked descriptor open (inherited), so the lock lasts until the last holder exits: this
    helper and the command. Kill the helper with SIGKILL and the lock stays until the command is gone,
    so a second command cannot start beside one that still runs. INT and TERM sent here are passed on to the child. The
    exit status is the child's, or 128+signal when a signal ended it; 127 / 126 when it cannot be run.
  - Usage errors exit 2 with one line on stderr.

Python 3.9, standard library only.
"""
import errno
import fcntl
import os
import signal
import stat
import subprocess
import sys

BUSY = 75
USAGE = 2
REFUSED = 73


def usage(msg):
    sys.stderr.write("with_lock: %s\n" % msg)
    sys.exit(USAGE)


def open_lock(path):
    """Open LOCKFILE without following a link; return the descriptor, or exit 73."""
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(path, flags, 0o600)
    except OSError as e:
        why = "is a link" if e.errno == errno.ELOOP else e.strerror
        sys.stderr.write("with_lock: cannot use lock file %s: %s\n" % (path, why))
        sys.exit(REFUSED)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        sys.stderr.write("with_lock: lock file %s is not a regular file\n" % path)
        sys.exit(REFUSED)
    return fd


def main(argv):
    if len(argv) < 4 or argv[2] != "--" or not argv[1]:
        usage("usage: with_lock.py LOCKFILE -- COMMAND [ARGS...]")
    lockfile, command = argv[1], argv[3:]
    fd = open_lock(lockfile)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as e:
        if e.errno in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
            sys.exit(BUSY)
        sys.stderr.write("with_lock: cannot lock %s: %s\n" % (lockfile, e.strerror))
        sys.exit(REFUSED)

    child = []
    early = []

    def forward(signum, _frame):
        if child:
            try:
                child[0].send_signal(signum)
            except OSError:
                pass
        else:
            early.append(signum)

    signal.signal(signal.SIGINT, forward)
    signal.signal(signal.SIGTERM, forward)
    try:
        # pass_fds: the child inherits the locked descriptor (it is close-on-exec here otherwise).
        proc = subprocess.Popen(command, pass_fds=(fd,))
    except FileNotFoundError:
        sys.stderr.write("with_lock: command not found: %s\n" % command[0])
        sys.exit(127)
    except OSError as e:
        sys.stderr.write("with_lock: cannot run %s: %s\n" % (command[0], e.strerror))
        sys.exit(126)
    child.append(proc)
    for signum in early:
        forward(signum, None)
    rc = proc.wait()
    sys.exit(128 - rc if rc < 0 else rc)


if __name__ == "__main__":
    main(sys.argv)
