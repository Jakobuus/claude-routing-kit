"""Process use of a tree, an entry, or working folders. Unknown always means keep.

below(path, timeout) uses lsof +D for a folder; item checks just the entry. Both ask only
about this user's processes and return (busy|idle|unknown, reason), ignoring this checker's
own rows. working_folders returns cwd paths or None; a miss says nothing about open files.
Real macOS and Linux lsof +D may exit 1 even with matches. Warnings, incomplete output,
missing lsof and timeouts stay unknown. Never use -w to hide an unreadable folder.
"""
import os
import shutil
import signal
import stat
import subprocess


def _run(args, timeout, executable, runner=None):
    binary = executable or shutil.which('lsof') or (
        '/usr/sbin/lsof' if os.access('/usr/sbin/lsof', os.X_OK) else '')
    if not binary:
        return None, '', 'lsof is not available to show that no process is still in it'
    try:
        if runner:
            code, out, err = runner([binary] + args, limit=timeout)
        else:
            with subprocess.Popen([binary] + args, cwd='/', stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  start_new_session=True) as proc:
                try:
                    out, err = proc.communicate(timeout=timeout)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.communicate()
                    return None, '', 'lsof timed out'
            code = proc.returncode
        return code, out.decode('utf-8', 'strict'), err.decode('utf-8', 'strict')
    except (OSError, UnicodeError):
        return None, '', 'lsof could not be run or read'


def _query(path, timeout, recursive, executable, runner=None):
    try:
        folder = stat.S_ISDIR(os.lstat(path).st_mode)
    except OSError:
        return 'unknown', 'lsof cannot check a missing or unreadable entry'
    # Match only this user's processes, ANDed with the requested entry/tree.
    args = ['-a', '-u', str(os.getuid())]
    args += ['+D', os.fspath(path)] if recursive and folder else ['--', os.fspath(path)]
    code, out, err = _run(args, timeout, executable, runner)
    unknown = ('unknown', 'lsof failed (exit %s), so it cannot be shown that no process is still in it' % code)
    if code is None:
        return 'unknown', err
    if code not in (0, 1) or err or (out and not out.endswith('\n')):
        return unknown
    if code == 1 and not out:
        return 'idle', ''
    lines = out.splitlines()
    if not lines or lines[0].split() != 'COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME'.split():
        return unknown
    rows = [line.split(None, 8) for line in lines[1:]]
    if not rows or any(len(row) != 9 or not row[1].isascii() or not row[1].isdigit() for row in rows):
        return unknown
    for row in rows:
        if row[1] != str(os.getpid()):
            return 'busy', 'a process still has its working directory or an open file in it: %s pid %s' % (row[0], row[1])
    return 'idle', ''


def below(path, timeout=None, *, executable=None, runner=None):
    """Every working folder and open file at or below a folder; a file means that file."""
    return _query(path, timeout, True, executable, runner)


def item(path, timeout=None, *, executable=None):
    """The entry itself, without walking a folder's children."""
    return _query(path, timeout, False, executable)


def working_folders(timeout=None, *, executable=None):
    """One whole snapshot of working folders, or None. A miss says nothing about open files."""
    code, out, err = _run(['-a', '-u', str(os.getuid()), '-d', 'cwd', '-Ffn'], timeout, executable)
    if code != 0 or err or not out.endswith('\n'):
        return None
    folders, stage = [], 'p'
    for line in out.splitlines():
        if stage == 'p' and line.startswith('p') and line[1:].isascii() and line[1:].isdigit():
            pid = line[1:]
            stage = 'f'
        elif stage == 'f' and line == 'fcwd':
            stage = 'n'
        elif stage == 'n' and line == 'n/proc/%s/cwd (readlink: Permission denied)' % pid:
            # Non-dumpable processes are invisible to the deep lsof check too.
            stage = 'p'
        elif stage == 'n' and line.startswith('n/') and ' (readlink:' not in line and '\\' not in line:
            folders.append(line[1:])
            stage = 'p'
        else:
            return None
    return folders if stage == 'p' else None
