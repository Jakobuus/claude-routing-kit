#!/usr/bin/env python3
"""Settle a build copy: prove that its work is saved in the run's patch, then delete that very copy.

This is the one place that deletes a copy an agent worked in. The end of a run (run_cleanup_checked in
lib/export.sh) and the tidy of kept copies both call it, so "the work is saved" means the same thing
everywhere, and the proof is always about the folder that is then deleted. It decides no policy (ages,
classes, who is warned): it answers one question about one copy and acts on the answer.

  settle.py settle KIT_HOME RECORD COPY REPO BASE      prints one line, and exits with it:
        deleted            0   the work is in RECORD/build.patch; leftovers saved; the copy is gone
        unsaved: <why>    10   the work is not shown to be saved; the copy is back where it was
        busy: <why>       11   a process has its working folder or an open file in it, or something in it
                               changed while it was being checked; the copy is where it was
        error: <why>       4   a step could not be done; the copy is back where it was, or <why> names
                               the folder in quarantine that holds it (or what is left of it)
  settle.py check KIT_HOME RECORD COPY REPO BASE       the same proof and nothing else: nothing is moved,
        saved or deleted, and no process is looked for. Prints saved (0), unsaved: <why> (10) or error: <why> (4).
  settle.py quarantined KIT_HOME [DIR...]              what a settle that was cut short left behind (below)
  settle.py recover KIT_HOME [DIR...]                  put back what is whole, then print what is still there
  settle.py busy COPY                                  for run_copy_busy: prints idle, busy: <why> or unknown: <why>
        (a process is in COPY; it cannot be found out). Looks only; exit 0.
  settle.py remove PARENT NAME                         delete the folder NAME in PARENT (links never followed,
        modes changed only on folders that must be entered); for the kit's own run folders

RECORD is the run folder with build.patch. COPY is the workspace, wherever it is. REPO and BASE are the
source repo and the base commit, as the caller knows them from a place the agent could not write.

What settle does, in this order, stopping at the first thing that fails:

 1. Looks for a process in the copy (lsof), then takes the copy aside: one rename, through an open
    descriptor of its parent, into the private folder .settling next to it. A small record of what was
    taken (name, device and inode, where from, which run) is written there first. After the move nothing
    can reach the copy by its old name: a build still writing by path fails instead of changing what is
    being judged. Then it looks for a process once more: one that entered before the move still shows.
    Only a whole answer of lsof's counts (busy); anything else is "cannot tell", and the copy stays.
 2. Notes what every folder of the copy looks like (retained.tree_seals), and proves the work is saved, on
    the copy as it now sits:
    - RECORD/build.patch is a plain file, read whole into a private copy that every later step uses, and
      it applies to BASE of REPO;
    - staging the copy again (run_build_patch_fresh, with the repo's own files taken from BASE) gives a
      patch that is byte for byte the same, and no submodule entry differs from BASE (a patch is made
      with submodules ignored and cannot hold that);
    - nothing outside the copy lives on its .git (no linked worktree), and the .git holds no work of its
      own that would go with it:
        a stash, or a commit that only another branch or ref reaches: unsaved, a person should look;
        content in the index that neither HEAD nor the working tree has at that path (staged, then
        changed or removed): unsaved;
        commits on HEAD's own history beyond BASE (and whatever else a ref holds that BASE does not reach:
        a tag on a blob, say): saved in step 3. They are fine because they are saved.
      Commits that only a reflog or ORIG_HEAD still knows (amended or reset away) are history the agent
      gave up: they are not kept and not saved. That is the rule, and it is deliberate.
 3. Saves what the patch cannot hold into the record (lib/workspace_files.py), all of it or nothing: the
    leftover files into a folder of this copy's own (RECORD/leftovers, RECORD/leftovers-2, ...: an
    earlier save of another copy of the same run is never touched), and the commits of step 2 as a git
    bundle beside it (<folder>-commits.bundle), made from the copy's .git with no transport and no hook,
    then fetched into a clone of REPO and compared object for object with what the copy holds. When the
    files and the bundle do not all fit the budget, or one cannot be saved: unsaved. Then it looks at
    build.patch once more (it must still be the bytes that were checked) and at every folder of the copy
    once more: anything added, removed or written since step 2 began means the proof is no longer about
    this copy, and that something is still at work in it (busy, and back it goes).
 4. Writes down that deleting begins, and deletes the copy from quarantine (retained.delete_tree: through
    descriptors, links never followed, no file's mode touched, no other file system entered). Only what was
    seen in step 3 is deleted: a folder that no longer looks as it did, or an entry that appeared since,
    stops the deletion right there.

Any failure in steps 1 to 3 puts the copy back under its old name; so does being told to stop (TERM, INT,
HUP), which is acted on between steps. Putting back never replaces anything (rename_noreplace): when
that name has been taken meanwhile the copy stays in quarantine, and the result line says where. Nothing
is deleted before step 4. When step 4 itself cannot finish, what is left stays in quarantine and the
result line says where.

A settle that is killed leaves the copy in .settling with its record. Nothing treats that as garbage:
  - the next settle next to it, and `recover`, put the copy back under its old name when the record is
    whole, the folder is the one the record names (device and inode), no settle still holds it (each holds
    a kernel lock on its record for as long as it lives), deleting had not begun, and the name is free.
    Nothing is deleted on the strength of an earlier proof: a copy that was proven and not yet deleted is
    whole, goes back, and is proven again by whoever settles it next;
  - a copy whose deletion had begun cannot be proven any more (it may not be whole). It is never put
    back and never deleted the rest of the way by itself: it is listed as partial until a person deletes
    it by hand or, for a kept copy, with kit-retained prune (finish, below);
  - everything else stays and is listed too. One line each, tab separated:
        STATE  PATH  WAS  RECORD  SINCE  WHY
    STATE: settling (a settle is at work on it), stranded (taken, whole, not put back yet: its old name
    is taken), partial (deleting it was cut short) or unknown (no usable record, or not the folder the
    record names: needs a person). WAS is the path it was taken from, SINCE epoch seconds, `-` when unknown.
A run folder that holds anything in .settling still has a copy: it must not be deleted as a finished record.

Python 3.9, standard library only.
"""
import sys
sys.dont_write_bytecode = True   # before the kit's own modules are loaded: nothing is written beside them

import errno
import fcntl
import hashlib
import json
import os
import re
import secrets
import shutil
import signal
import stat
import subprocess
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import retained
import workspace_files

NOFOLLOW_DIR = retained.NOFOLLOW_DIR
EXPORT_SH = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'export.sh')
QUARANTINE = '.settling'
RECORD_SUFFIX, DELETING_SUFFIX, TEMP_PREFIX = '.json', '.deleting', '.tmp.'
PROVED_SUFFIX = '.proved'   # what an earlier version wrote before it deleted: deleting may have begun
RECORD_LIMIT = 1 << 16
EXIT = {'deleted': 0, 'saved': 0, 'unsaved': 10, 'busy': 11, 'error': 4}
MATCH_LOST = 'the copy no longer matches build.patch (staging it again gives a different patch, or fails)'
GIT_UNREAD = "the copy's .git cannot be read, so it cannot be shown to hold no work of its own"
# No transport may run while the copy's own .git is read: a missing object in a "partial clone" would
# otherwise be fetched from whatever its config names as the remote, and that can be a command.
NO_TRANSPORT = ['-c', 'protocol.allow=never'] + [arg for name in ('ext', 'fd', 'file', 'ftp', 'ftps', 'git', 'http', 'https', 'ssh')
                                                 for arg in ('-c', 'protocol.%s.allow=never' % name)]
READ_ONLY_GIT = {'GIT_NO_LAZY_FETCH': '1', 'GIT_NO_REPLACE_OBJECTS': '1', 'GIT_TERMINAL_PROMPT': '0'}
# The longest one question to the copy's own .git may take. Its config can name a file for git to read
# (include.path), and that file can be a pipe nobody writes to: without a limit the end of a run would wait
# for ever. A question that is not answered in time is a .git that cannot be read. Writing the bundle of a
# copy's commits is the one that can honestly take long.
COPY_GIT_SECONDS, COPY_BUNDLE_SECONDS = 120, 900
EMPTY_BLOBS = ('e69de29bb2d1d6434b8b29ae775ad8c2e48c5391', '473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813')


class Unsaved(Exception):
    """The work in the copy is not shown to be in the patch (the proof failed, or could not be made)."""


class Trouble(Exception):
    """A step of settle itself could not be done."""


class BusyNow(Exception):
    """A process is in the copy."""


class Stopped(Exception):
    """This process was told to stop (a signal). Raised only by stop_check, never out of the blue."""


def one_line(text):
    return ' '.join(str(text).split())


# --- stopping, and the programs settle runs ---------------------------------------------------------------
# A signal never interrupts a step half way: the handler notes it and stops the program that is running, and
# the next stop_check raises Stopped at a place where the copy can be put back in order.

STOP = []       # the signals received
RUNNING = []    # the process group of the program being waited for


def on_signal(signum, _frame):
    STOP.append(signum)
    for group in RUNNING:
        try:
            os.killpg(group, signal.SIGKILL if len(STOP) > 1 else signal.SIGTERM)
        except OSError:
            pass


def stop_on_signals():
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, on_signal)


def stop_check():
    if STOP:
        raise Stopped('stopped by signal %d' % STOP[0])


def run(argv, env=None, limit=None):
    """Run a program in a process group of its own and wait for it: (status, stdout, stderr). Stopped when
    this process was told to stop before or while it ran (the program is then stopped too). LIMIT: seconds
    it may take; after that its whole group is killed, and the status is that of a killed program."""
    stop_check()
    proc = subprocess.Popen(argv, cwd='/', env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, start_new_session=True)
    RUNNING.append(proc.pid)
    try:
        if STOP:   # a signal between the check and the list: the handler did not see this program
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                pass
        try:
            out, err = proc.communicate(timeout=limit)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
            out, err = proc.communicate()
    finally:
        RUNNING.remove(proc.pid)
    stop_check()
    return proc.returncode, out, err


def git(args, env=None, limit=None):
    """git with nothing from the host (workspace_files.git_command), as a finished (status, stdout)."""
    argv, safe_env = workspace_files.git_command(args, env)
    try:
        code, out, _ = run(argv, safe_env, limit)
    except OSError:
        return 127, b''
    return code, out


def git_ok(args, env=None):
    return git(args, env)[0] == 0


def busy(path):
    """('idle', '') when no process has its working folder or an open file in the folder PATH; ('busy', why)
    when one has; ('unknown', why) when that cannot be shown. Only a whole answer of lsof's is an answer
    (review 3, finding 9), and what a whole answer looks like is what the real lsof does (pinned in
    tests/test_settle.sh): with nothing open in the folder it exits 1 and prints nothing at all; with
    something open it exits 0 and prints its table. So:
      rows under the table's header: a process is there (busy, whatever else it said);
      exit 1, nothing on either output: nobody is there. So is exit 0 with a table that holds only this
      process itself;
      everything else is "cannot tell": any other exit status (an lsof that was killed, a silent exit 2),
      anything on its error output (a folder of the copy it could not open hides the files open in it; a
      warning about some other place means the listing may not be whole), output that is not its table."""
    exe = shutil.which('lsof') or ('/usr/sbin/lsof' if os.access('/usr/sbin/lsof', os.X_OK) else '')
    if not exe:
        return 'unknown', 'lsof is not available to show that no process is still in it'
    try:
        code, out, err = run([exe, '+D', path], dict(os.environ))
    except OSError:
        return 'unknown', 'lsof could not be run, so it cannot be shown that no process is still in it'
    lines = out.decode('utf-8', 'replace').splitlines()
    table = bool(lines) and lines[0].startswith('COMMAND')
    rows = [row for row in (line.split() for line in lines[1:]) if len(row) >= 2 and row[1] != str(os.getpid())]
    if table and rows:
        return 'busy', 'a process still has its working directory or an open file in it: %s pid %s' % (rows[0][0], rows[0][1])
    if not err.strip() and ((code == 1 and not lines) or (code == 0 and table)):
        return 'idle', ''
    return 'unknown', 'lsof failed (exit %d), so it cannot be shown that no process is still in it' % code


def rename_noreplace(src, dst, src_dir_fd, dst_dir_fd):
    """Rename SRC (in the folder SRC_DIR_FD) to DST (in DST_DIR_FD), only when nothing is at DST: the
    system's own rename that looks and moves in one step (macOS renameatx_np with RENAME_EXCL, Linux
    renameat2 with RENAME_NOREPLACE). FileExistsError when anything is there, an empty folder included,
    and then nothing has moved (review 3, finding 12). Where the system or the file system has no such
    call, it is a look and then a plain rename: between the two an empty folder that appears could still
    be replaced (a file, or a folder with something in it, could not)."""
    call = _noreplace_call()
    if call is not None:
        import ctypes
        if call(src_dir_fd, os.fsencode(src), dst_dir_fd, os.fsencode(dst)) == 0:
            return
        code = ctypes.get_errno()
        if code not in (errno.ENOSYS, errno.EINVAL, errno.ENOTSUP):
            raise OSError(code, os.strerror(code), dst)
    if lstat(dst, dst_dir_fd) is not None:
        raise FileExistsError(errno.EEXIST, os.strerror(errno.EEXIST), dst)
    os.rename(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)


_NOREPLACE = []


def _noreplace_call():
    """The C library's no-replace rename as call(from_fd, from, to_fd, to) -> 0 or -1, None when it has none."""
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


# --- the proof ------------------------------------------------------------------------------------------

def same_bytes(one, other):
    """True when the two files hold the same bytes (read in full; no shortcut by size or time alone)."""
    with open(one, 'rb') as a, open(other, 'rb') as b:
        while True:
            x, y = a.read(1 << 20), b.read(1 << 20)
            if x != y:
                return False
            if not x:
                return True


def copy_patch(record, dest):
    """Read RECORD/build.patch, whole, into the private file DEST. Unsaved when it is not there, is not a
    plain file, or changed while it was read."""
    try:
        record_fd = os.open(record, NOFOLLOW_DIR)
    except OSError:
        raise Unsaved('no build.patch saved (no run folder at %s)' % record)
    try:
        fd = os.open('build.patch', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=record_fd)
    except FileNotFoundError:
        raise Unsaved('no build.patch saved')
    except OSError:
        raise Unsaved('build.patch is not a plain file')
    finally:
        os.close(record_fd)
    with os.fdopen(fd, 'rb') as source:
        first = os.fstat(source.fileno())
        if not stat.S_ISREG(first.st_mode):
            raise Unsaved('build.patch is not a plain file')
        with open(dest, 'xb') as out:
            shutil.copyfileobj(source, out, 1 << 20)
        last = os.fstat(source.fileno())
    if os.path.getsize(dest) != first.st_size or (last.st_size, last.st_mtime_ns) != (first.st_size, first.st_mtime_ns):
        raise Unsaved('build.patch changed while it was being read')


def patch_still(record, patch):
    """Unsaved unless RECORD/build.patch still holds the bytes that were checked."""
    again = patch + '.again'
    try:
        copy_patch(record, again)
        if not same_bytes(patch, again):
            raise Unsaved('build.patch changed while the copy was being checked')
    finally:
        try:
            os.unlink(again)
        except OSError:
            pass


def base_clone(repo, work):
    """A throwaway clone of REPO in WORK, made once: nothing of the repo's own config, index or working
    tree takes part in what is checked there. None when it cannot be made."""
    clone = os.path.join(work, 'verify')
    if os.path.isdir(clone):
        return clone
    # git_command denies transports by default; this explicit local copy needs only file transport.
    return clone if git_ok(['-c', 'protocol.file.allow=always', 'clone', '--no-local', '--no-checkout', '--quiet', repo, clone]) else None


def patch_applies(repo, base, patch, work):
    """True when PATCH applies to BASE of REPO, checked in the throwaway clone."""
    clone = base_clone(repo, work)
    return (clone is not None and git_ok(['-C', clone, 'read-tree', base])
            and git_ok(['-C', clone, 'apply', '--cached', '--check', patch]))


def staged_again(kit_home, record, copy, repo, base, out):
    """Stage the copy again, exactly as a build's patch is made (the one implementation, in export.sh), into
    OUT. True when that worked. Unsaved when a submodule entry differs from BASE: the staging says so in a
    file of its own, because the patch, made with submodules ignored, never would (review 3, finding 7)."""
    script = '. "$1"; run_build_patch_fresh "$2" "$3" "$4" "$5" "$6" "$7"'
    env = dict(os.environ, ROUTING_KIT_HOME=kit_home)
    gitlinks = out + '.gitlinks'
    code, _, _ = run([shutil.which('bash') or '/bin/bash', '-c', script, '_', EXPORT_SH, copy, repo, base, out, record, gitlinks], env=env)
    try:
        with open(gitlinks, 'rb') as listed:
            differs = one_line(listed.read(4096).decode('utf-8', 'replace'))
    except OSError:
        differs = ''
    if differs:
        raise Unsaved('a submodule entry differs from the base commit, and a patch cannot hold that (%s)' % differs)
    return code == 0 and os.path.isfile(out) and not os.path.islink(out)


def plain_git_dir(copy):
    """True while the copy's .git is still the plain folder the export made. One that became a link or a
    gitfile, or gained a commondir or gitdir file, has its refs and objects somewhere else: asking it would
    answer for another repository."""
    def kind(*names):
        try:
            return stat.S_IFMT(os.lstat(os.path.join(copy, '.git', *names)).st_mode)
        except OSError:
            return None
    return (kind() == stat.S_IFDIR and kind('objects') == stat.S_IFDIR and kind('refs') == stat.S_IFDIR
            and kind('HEAD') == stat.S_IFREG and kind('commondir') is None and kind('gitdir') is None)


def stalls_git(copy):
    """True when the copy's .git holds something git could wait on for ever, or be led away by: a pipe,
    socket or device (a pipe where the index should be stalls whoever reads it), or a link that leads to
    one. Also True when a folder in it cannot be listed. Plain files, folders, and links to those are what
    a .git is made of."""
    def unlistable(error):
        raise error
    try:
        for folder, dirs, files in os.walk(os.path.join(copy, '.git'), onerror=unlistable):
            for name in dirs + files:
                path = os.path.join(folder, name)
                st = os.lstat(path)
                if stat.S_ISLNK(st.st_mode):
                    try:
                        st = os.stat(path)
                    except OSError:
                        continue   # it leads nowhere: there is nothing to read
                if not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode)):
                    return True
    except OSError:
        return True
    return False


def copy_git(copy):
    """ask(*args) -> (status, stdout): git on the copy's own .git, read with git's safe settings and with
    every transport switched off. Nothing is written, nothing the copy's config names is run, and no
    question may take longer than COPY_GIT_SECONDS (a `bundle` COPY_BUNDLE_SECONDS)."""
    return lambda *args: git(NO_TRANSPORT + ['--git-dir', os.path.join(copy, '.git')] + list(args), READ_ONLY_GIT,
                             COPY_BUNDLE_SECONDS if args[:1] == ('bundle',) else COPY_GIT_SECONDS)


def linked_worktree(copy):
    """Where a worktree lies that is linked to the copy's .git (`git worktree add`): its files are outside
    the copy, its index, HEAD and refs inside the copy's .git, and it stops working when that goes. ''
    when there is none. Unsaved when that cannot be told."""
    folder = os.path.join(copy, '.git', 'worktrees')
    try:
        if not stat.S_ISDIR(os.lstat(folder).st_mode):
            raise Unsaved(GIT_UNREAD)
        names = sorted(os.listdir(folder))
    except FileNotFoundError:
        return ''
    except OSError:
        raise Unsaved(GIT_UNREAD)
    if not names:
        return ''
    where = os.path.join(folder, names[0])
    try:   # its gitdir file names the .git file in the worktree's own folder
        fd = os.open(os.path.join(where, 'gitdir'), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            named = os.read(fd, 4096).decode('utf-8', 'replace').strip() if stat.S_ISREG(os.fstat(fd).st_mode) else ''
        finally:
            os.close(fd)
        if named:
            where = named[:-len('/.git')] if named.endswith('/.git') else named
    except OSError:
        pass
    return one_line(where)


def worktree_blob(copy_fd, path, algorithm):
    """The id git would give what the working tree has at PATH (a file's bytes as they are, a link's
    target), or None when no file or link is there. Read through descriptors; no link is followed."""
    try:
        parent, name = workspace_files._open_parent(copy_fd, os.fsdecode(path))
    except OSError:
        return None
    try:
        st = os.lstat(name, dir_fd=parent)
        if stat.S_ISLNK(st.st_mode):
            data = os.fsencode(os.readlink(name, dir_fd=parent))
            return hashlib.new(algorithm, b'blob %d\0' % len(data) + data).hexdigest()
        if not stat.S_ISREG(st.st_mode):
            return None
        with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent), 'rb') as reader:
            size = os.fstat(reader.fileno()).st_size
            digest, seen = hashlib.new(algorithm, b'blob %d\0' % size), 0
            for data in iter(lambda: reader.read(1 << 20), b''):
                digest.update(data)
                seen += len(data)
        return digest.hexdigest() if seen == size else None
    except OSError:
        return None
    finally:
        os.close(parent)


def listed(out):
    """[(mode, id, path)] from the NUL-separated output of `git ls-files -s` or `git ls-tree -r`; None when a
    line is not what those print."""
    found = []
    for item in out.split(b'\0'):
        if not item:
            continue
        meta, tab, path = item.partition(b'\t')
        bits = meta.split()
        if not tab or len(bits) != 3:
            return None
        # ls-files -s: mode id stage; ls-tree: mode type id
        found.append((bits[0], (bits[2] if bits[1] in (b'blob', b'commit', b'tree') else bits[1]).decode('ascii', 'replace'), path))
    return found


def nothing_only_staged(copy, ask):
    """Unsaved when the copy's index holds content for a path that neither HEAD nor the working tree has
    there: something that was staged and then changed or removed is in no commit, in no patch, and would go
    with the copy (review 3, finding 1). Nothing tries to save it: it is rare, and a person should look.
    Compared as git ids, the working tree's taken from the bytes on disk; where a filter or a line-ending
    rule made git store other bytes than the file has, that is a difference, and the copy stays."""
    code, out = ask('ls-files', '-s', '-z')
    staged = listed(out) if code == 0 else None
    if staged is None:
        raise Unsaved(GIT_UNREAD)
    if not staged:
        return
    code, out = ask('ls-tree', '-r', '-z', 'HEAD')
    head = listed(out) if code == 0 else None
    if head is None:
        raise Unsaved(GIT_UNREAD)
    in_head = dict((path, oid) for _mode, oid, path in head)
    try:
        copy_fd = os.open(copy, NOFOLLOW_DIR)
    except OSError:
        raise Unsaved(GIT_UNREAD)
    try:
        for mode, oid, path in staged:
            if in_head.get(path) == oid or oid in EMPTY_BLOBS:
                continue   # what HEAD has; or an entry that holds nothing (a file only meant to be added)
            if mode != b'160000' and worktree_blob(copy_fd, path, 'sha256' if len(oid) == 64 else 'sha1') == oid:
                continue
            raise Unsaved('staged content that is in no commit and not in the working tree (%s)' % one_line(os.fsdecode(path)))
    finally:
        os.close(copy_fd)


def no_work_in_git(copy, base):
    """Unsaved unless the copy's own .git holds no work that would be lost with it: no worktree outside the
    copy lives on it, there is no stash, every commit it reaches from a ref is in the history of HEAD or of
    BASE, and its index holds nothing that only it has. (The commits on HEAD's own history are saved as a
    bundle before the copy goes: commits_beyond.)"""
    if not plain_git_dir(copy) or stalls_git(copy):
        raise Unsaved(GIT_UNREAD)
    outside = linked_worktree(copy)
    if outside:
        raise Unsaved("another worktree uses this copy's git directory (%s)" % outside)
    ask = copy_git(copy)
    code, out = ask('rev-parse', '-q', '--verify', 'refs/stash')
    if code not in (0, 1) or (code == 1 and out.strip()):
        raise Unsaved(GIT_UNREAD)
    if code == 0:
        raise Unsaved("the copy's .git holds work the patch does not: a stash (refs/stash)")
    code, out = ask('rev-list', '-n', '100', '--all', '--not', 'HEAD', base, '--')
    if code != 0:
        raise Unsaved(GIT_UNREAD)
    commits = out.decode('ascii', 'replace').split()
    if commits:
        raise Unsaved("the copy's .git holds work the patch does not: %s outside the history of HEAD (%s)" % (
            '1 commit' if len(commits) == 1 else '%d%s commits' % (len(commits), ' or more' if len(commits) == 100 else ''),
            ', '.join(commit[:12] for commit in commits[:3])))
    nothing_only_staged(copy, ask)


def object_ids(out):
    return set(line.split()[0] for line in out.decode('ascii', 'replace').splitlines() if line.strip())


def commits_beyond(copy, repo, base, work):
    """Everything the copy's own .git holds, from any ref or from HEAD, that BASE does not reach: the commits
    the agent made, and whatever else a ref holds (a tag on a blob). They are scratch, the build's result is
    its working tree as a patch, but scratch that exists nowhere else does not vanish with the copy: it is
    written into a git bundle in WORK (--all and HEAD, not BASE), which the save then puts in the record.
    Returns (path of the bundle, how many commits it holds), or None when there is nothing beyond BASE.
    The bundle is trusted only after it was fetched into a clone of REPO and what arrived there is, object
    for object, what the copy holds: Unsaved when it cannot be made, read by the repo, or shown to be whole."""
    ask = copy_git(copy)
    code, out = ask('rev-list', '--objects', '--all', 'HEAD', '--not', base, '--')
    if code != 0:
        raise Unsaved(GIT_UNREAD)
    wanted = object_ids(out)
    if not wanted:
        return None
    code, out = ask('rev-list', '--count', '--all', 'HEAD', '--not', base, '--')
    count = int(out) if code == 0 and out.strip().isdigit() else 0
    failed = Unsaved("the copy's .git holds %s that the patch does not, and %s could not be saved as a bundle "
                     "that the repo can read" % ('1 commit' if count == 1 else '%d commits' % count if count else 'work',
                                                 'it' if count == 1 else 'they' if count else 'it'))
    bundle = os.path.join(work, 'commits.bundle')
    if ask('bundle', 'create', bundle, '--all', 'HEAD', '--not', base)[0] != 0 or os.path.islink(bundle) or not os.path.isfile(bundle):
        raise failed
    clone = base_clone(repo, work)
    if clone is None or not git_ok(['-C', clone, 'bundle', 'verify', bundle]):
        raise failed
    code, out = git(['-C', clone, 'bundle', 'list-heads', bundle])
    if code != 0:
        raise failed
    refs = ['+refs/*:refs/kit-copy/refs/*']
    if any(line.split(None, 1)[1:] == ['HEAD'] for line in out.decode('utf-8', 'replace').splitlines()):
        refs.append('+HEAD:refs/kit-copy/HEAD')
    # The bundle is a local file just written in our private verification folder.
    if not git_ok(['-c', 'protocol.file.allow=always', '-C', clone, 'fetch', '--quiet', '--no-tags', bundle] + refs):
        raise failed
    code, out = git(['-C', clone, 'rev-list', '--objects', '--glob=refs/kit-copy/', '--not', base, '--'])
    if code != 0 or object_ids(out) != wanted:
        raise failed
    return bundle, count


def prove(kit_home, record, copy, repo, base, work):
    """Unsaved unless the work in the folder COPY is in RECORD/build.patch. Returns the private copy of the
    patch that was checked (in WORK), for patch_still."""
    if not repo or not os.path.isdir(repo) or not re.fullmatch(r'[0-9A-Fa-f]{7,64}', base or ''):
        raise Unsaved('build.patch cannot be checked (no repo or base commit)')
    patch = os.path.join(work, 'build.patch')
    copy_patch(record, patch)
    if os.path.getsize(patch) and not patch_applies(repo, base, patch, work):
        raise Unsaved('build.patch does not apply to the base commit')
    again = os.path.join(work, 'again.patch')
    if not staged_again(kit_home, record, copy, repo, base, again) or not same_bytes(patch, again):
        raise Unsaved(MATCH_LOST)
    no_work_in_git(copy, base)
    return patch


class Work:
    """A private scratch folder in the kit home, removed when done."""

    def __init__(self, kit_home):
        self.kit_home = kit_home

    def __enter__(self):
        try:
            self.path = tempfile.mkdtemp(prefix='settle-', dir=self.kit_home)
        except OSError as error:
            raise Trouble('no scratch folder could be made in %s (%s)' % (self.kit_home, error.strerror))
        return self.path

    def __exit__(self, *exc):
        try:
            fd = os.open(self.kit_home, os.O_RDONLY | os.O_DIRECTORY)
            try:
                retained.delete_tree(fd, os.path.basename(self.path), True)
            finally:
                os.close(fd)
        except OSError:
            pass
        return False


# --- quarantine ------------------------------------------------------------------------------------------

def same_folder(one, other):
    return stat.S_ISDIR(one.st_mode) and (one.st_dev, one.st_ino) == (other.st_dev, other.st_ino)


def lstat(name, dir_fd):
    try:
        return os.lstat(name, dir_fd=dir_fd)
    except FileNotFoundError:
        return None


def forget(dir_fd, *names):
    for name in names:
        try:
            os.unlink(name, dir_fd=dir_fd)
        except OSError:
            pass


def open_quarantine(parent_fd, create):
    """The private folder .settling in the folder PARENT_FD, as a descriptor; None when it is not there and
    is not to be made. A link or a file in its place, or a folder that is not this user's, is refused."""
    if create:
        try:
            os.mkdir(QUARANTINE, 0o700, dir_fd=parent_fd)
        except FileExistsError:
            pass
    try:
        fd = os.open(QUARANTINE, NOFOLLOW_DIR, dir_fd=parent_fd)
    except FileNotFoundError:
        if create:
            raise
        return None
    try:
        if os.fstat(fd).st_uid != os.geteuid():
            raise OSError('%s is not this user\'s folder' % QUARANTINE)
        if create:
            os.fchmod(fd, 0o700)
    except OSError:
        os.close(fd)
        raise
    return fd


class Taken:
    """A copy taken aside. Made by taking it; ended by put_back or delete."""

    def __init__(self, parent_fd, parent_path, name, record, repo, base):
        self.parent_fd, self.name, self.lock_fd, self.q_fd = parent_fd, name, None, None
        self.origin, self.deleting = os.path.join(parent_path, name), False
        self.seen = lstat(name, parent_fd)
        if self.seen is None or not stat.S_ISDIR(self.seen.st_mode):
            raise Trouble('no copy at %s (a folder is expected there)' % os.path.join(parent_path, name))
        self.entry = '%s.%d.%s' % (name[:120], os.getpid(), secrets.token_hex(4))
        self.path = os.path.join(parent_path, QUARANTINE, self.entry)
        fields = {'v': 1, 'name': name, 'dev': self.seen.st_dev, 'ino': self.seen.st_ino, 'pid': os.getpid(),
                  'at': int(time.time()), 'copy': self.origin, 'record': record,
                  'repo': repo, 'base': base}
        for attempt in (1, 2):   # a settle that ends next to this one takes the empty folder away: once more
            try:
                self.q_fd = open_quarantine(parent_fd, True)
                self.write_record(fields)
                break
            except OSError as error:
                self.release()
                if attempt == 2:
                    try:
                        os.rmdir(QUARANTINE, dir_fd=parent_fd)   # only when it is empty
                    except OSError:
                        pass
                    raise Trouble('the quarantine folder %s could not be used (%s)' % (
                        os.path.join(parent_path, QUARANTINE), error.strerror or error))
        try:
            rename_noreplace(name, self.entry, parent_fd, self.q_fd)
        except OSError as error:
            self.drop_record()
            raise Trouble('the copy could not be taken aside (%s)' % (error.strerror or error))
        try:
            self.check_same()
        except Trouble as error:
            # What came along is not the folder that was named: back with it, whatever it is.
            if not self.put_back():
                raise Trouble('%s; what was taken is in %s' % (error, self.path))
            raise

    def write_record(self, fields):
        """The record of what is taken, written and locked under a name of its own, made durable, and only
        then given its real name: whoever finds it under that name finds it whole and locked."""
        temp = TEMP_PREFIX + self.entry + RECORD_SUFFIX
        self.lock_fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=self.q_fd)
        try:
            fcntl.flock(self.lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            os.write(self.lock_fd, (json.dumps(fields, sort_keys=True) + '\n').encode())
            os.fsync(self.lock_fd)
            os.rename(temp, self.entry + RECORD_SUFFIX, src_dir_fd=self.q_fd, dst_dir_fd=self.q_fd)
            os.fsync(self.q_fd)
        except OSError:
            forget(self.q_fd, temp)
            raise

    def release(self):
        """Let go of the quarantine folder (and of the lock on the record) without changing what is in it."""
        for fd in (self.lock_fd, self.q_fd):
            if fd is not None:
                os.close(fd)
        self.lock_fd = self.q_fd = None

    def drop_record(self):
        """The copy is no longer in quarantine: its record goes, and the folder too when it is empty."""
        forget(self.q_fd, self.entry + RECORD_SUFFIX, self.entry + DELETING_SUFFIX)
        self.release()
        try:
            os.rmdir(QUARANTINE, dir_fd=self.parent_fd)
        except OSError:
            pass

    def check_same(self):
        """Trouble unless the folder in quarantine, by descriptor and by its path, is the one that was taken."""
        try:
            held, by_path = os.lstat(self.entry, dir_fd=self.q_fd), os.lstat(self.path)
        except OSError:
            held = by_path = None
        if held is None or not same_folder(held, self.seen) or not same_folder(by_path, self.seen):
            raise Trouble('the copy was replaced by something else while it was being settled')

    def put_back(self):
        """Move the copy back under its old name, which never replaces anything: when that name is taken, by
        whatever, or the move fails, this returns False and the copy stays where it is, with its record, for
        `recover` and for a person."""
        try:
            rename_noreplace(self.entry, self.name, self.q_fd, self.parent_fd)
        except OSError:
            self.release()
            return False
        self.drop_record()
        return True

    def mark_deleting(self):
        """Write down, durably, that deleting this copy begins: from here on nobody may take what is in
        quarantine for a whole copy (it is never put back), and nobody finishes the deletion by itself
        either, because what was proven was the whole copy and may not be true of what is left. OSError
        when it cannot be written: nothing was deleted, and the copy can still go back."""
        self.check_same()
        try:
            os.close(os.open(self.entry + DELETING_SUFFIX, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=self.q_fd))
            os.fsync(self.q_fd)
        except OSError:
            forget(self.q_fd, self.entry + DELETING_SUFFIX)
            raise
        self.deleting = True

    def delete(self, expect=None):
        """Delete the copy. EXPECT (retained.tree_seals from the last look at it): only what was seen then
        is deleted (retained.delete_tree). OSError when it does not finish: what is left stays in
        quarantine, recorded as partial."""
        try:
            if not self.deleting:
                self.mark_deleting()
            retained.delete_tree(self.q_fd, self.entry, expect=expect)
        except Trouble as error:
            self.release()
            raise OSError(errno.ESTALE, str(error))
        except OSError:
            self.release()
            raise
        self.drop_record()


def read_record(q_fd, entry):
    """(fields, descriptor) for the record of ENTRY. Fields: 'held' when a settle holds the record (it is at
    work on the copy), None when the record is missing, not a plain file, too long, or not what settle
    writes; else the dict. The descriptor (None when there is none) holds the record's lock: close it."""
    try:
        fd = os.open(entry + RECORD_SUFFIX, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=q_fd)
    except OSError:
        return None, None
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return 'held', None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None, fd
        text = os.read(fd, RECORD_LIMIT + 1)
        if len(text) > RECORD_LIMIT:   # a read that hit the limit is not a whole record
            return None, fd
        value = json.loads(text.decode('utf-8'))
    except (OSError, ValueError):
        return None, fd
    name = value.get('name') if isinstance(value, dict) else None
    if (isinstance(name, str) and name not in ('', '.', '..') and '/' not in name and '\0' not in name
            and all(type(value.get(key)) is int for key in ('dev', 'ino'))):
        return value, fd
    return None, fd


def entry_of(q_fd, name):
    """The quarantine entry that the note NAME belongs to; None when NAME is not one of settle's notes (a
    record, a mark that deleting began, a record being written: plain files with those names)."""
    st = lstat(name, q_fd)
    if st is None or not stat.S_ISREG(st.st_mode):
        return None
    if name.startswith(TEMP_PREFIX) and name.endswith(RECORD_SUFFIX):
        return name[len(TEMP_PREFIX):-len(RECORD_SUFFIX)]
    for suffix in (RECORD_SUFFIX, DELETING_SUFFIX, PROVED_SUFFIX):
        if name.endswith(suffix):
            return name[:-len(suffix)]
    return None


def sweep_note(q_fd, name, entry):
    """A note with no folder beside it is what a settle left that ended, or that died before the move. It
    goes unless a settle still holds the record of its entry (one that is about to move its copy in, or has
    just deleted it), or the note itself."""
    for held in (entry + RECORD_SUFFIX, name):
        try:
            fd = os.open(held, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=q_fd)
        except FileNotFoundError:
            continue
        except OSError:
            return
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return
        finally:
            os.close(fd)
    if lstat(entry, q_fd) is None:
        forget(q_fd, name)


def look(parent_path, act):
    """What is in the quarantine folder of PARENT_PATH: a list of (state, path, was, record, since, why).
    With ACT, first put back what is whole and can be put back; nothing is ever deleted here. Raises
    OSError when the place cannot be read."""
    try:
        parent_fd = os.open(parent_path, NOFOLLOW_DIR)
    except FileNotFoundError:
        return []
    try:
        q_fd = open_quarantine(parent_fd, False)
        if q_fd is None:
            return []
        try:
            rows = []
            for name in sorted(os.listdir(q_fd)):
                entry = entry_of(q_fd, name)
                if entry is None:
                    row = look_at(parent_fd, parent_path, q_fd, name, act)
                    if row is not None:
                        rows.append(row)
                elif act and lstat(entry, q_fd) is None:
                    sweep_note(q_fd, name, entry)
            return rows
        finally:
            os.close(q_fd)
            if act:
                try:
                    os.rmdir(QUARANTINE, dir_fd=parent_fd)
                except OSError:
                    pass
    finally:
        os.close(parent_fd)


def cut_short(q_fd, name):
    """True when deleting the entry NAME had begun (or, for what an earlier version left, may have)."""
    return lstat(name + DELETING_SUFFIX, q_fd) is not None or lstat(name + PROVED_SUFFIX, q_fd) is not None


def look_at(parent_fd, parent_path, q_fd, name, act):
    """One entry of a quarantine folder: its row, or None when ACT put it back."""
    path = os.path.join(parent_path, QUARANTINE, name)
    st = lstat(name, q_fd)
    if st is None:
        return None
    fields, fd = read_record(q_fd, name)
    try:
        if fields == 'held':
            return ('settling', path, '-', '-', '-', 'a settle is at work on it')
        if fields is None:
            return ('unknown', path, '-', '-', '-', 'no usable record of what it is: it needs a look')
        was, record = one_line(fields.get('copy') or '-'), one_line(fields.get('record') or '-')
        since = str(fields['at']) if type(fields.get('at')) is int else '-'
        if not stat.S_ISDIR(st.st_mode) or (st.st_dev, st.st_ino) != (fields['dev'], fields['ino']):
            return ('unknown', path, was, record, since, 'it is not the folder its record names: it needs a look')
        if cut_short(q_fd, name):
            return ('partial', path, was, record, since, 'deleting it was cut short: what is left may not be a whole copy, and '
                    'nothing puts it back or deletes it by itself (look at it, then delete it by hand or with kit-retained prune)')
        if not act:
            taken = lstat(fields['name'], parent_fd) is not None
            return ('stranded', path, was, record, since, 'a settle was cut short, and its old name is taken' if taken
                    else 'a settle was cut short; the next settle or recover puts it back')
        try:
            rename_noreplace(name, fields['name'], q_fd, parent_fd)
        except FileExistsError:
            return ('stranded', path, was, record, since, 'a settle was cut short, and its old name is taken')
        except OSError as error:
            return ('stranded', path, was, record, since, 'a settle was cut short; it could not be put back (%s)' % (error.strerror or error))
        forget(q_fd, name + RECORD_SUFFIX)
        return None
    finally:
        if fd is not None:
            os.close(fd)


def finish(parent_path, path):
    """Delete what is left of the copy at PATH, in the quarantine folder of PARENT_PATH, whose deletion was
    cut short. Nothing calls this by itself: it is for a person's own command (kit-retained prune). The same
    care as everywhere: the entry must be the folder its record names, deleting must have begun, and no
    settle may hold it. Returns '' when it is gone, else why it was left."""
    name = os.path.basename(path)
    if name in ('', '.', '..') or os.path.join(parent_path, QUARANTINE, name) != path:
        return 'it is not in the quarantine folder of %s' % parent_path
    try:
        parent_fd = os.open(parent_path, NOFOLLOW_DIR)
    except OSError as error:
        return one_line(error.strerror or error)
    try:
        try:
            q_fd = open_quarantine(parent_fd, False)
        except OSError as error:
            return one_line(error.strerror or error)
        if q_fd is None:
            return 'it is not there any more'
        try:
            st = lstat(name, q_fd)
            fields, fd = read_record(q_fd, name)
            try:
                if st is None:
                    return 'it is not there any more'
                if fields == 'held':
                    return 'a settle is at work on it'
                if fields is None or not stat.S_ISDIR(st.st_mode) or (st.st_dev, st.st_ino) != (fields['dev'], fields['ino']):
                    return 'it is not the folder its record names'
                if not cut_short(q_fd, name):
                    return 'deleting it had not begun: it is a whole copy'
                try:
                    retained.delete_tree(q_fd, name)
                except OSError as error:
                    return one_line(error.strerror or error)
                forget(q_fd, name + RECORD_SUFFIX, name + DELETING_SUFFIX, name + PROVED_SUFFIX)
                return ''
            finally:
                if fd is not None:
                    os.close(fd)
        finally:
            os.close(q_fd)
            try:
                os.rmdir(QUARANTINE, dir_fd=parent_fd)
            except OSError:
                pass
    finally:
        os.close(parent_fd)


def places(kit_home, given):
    """The folders whose quarantine is looked at: those given, or every place the kit keeps a copy."""
    if given:
        return [os.path.abspath(path) for path in given]
    found = [os.path.join(kit_home, 'retained')]
    runs = os.path.join(kit_home, 'runs')
    try:
        found += [os.path.join(runs, name) for name in sorted(os.listdir(runs))
                  if not os.path.islink(os.path.join(runs, name)) and os.path.isdir(os.path.join(runs, name))]
    except OSError:
        pass
    return found


def report(kit_home, given, act):
    failed = 0
    for place in places(kit_home, given):
        try:
            rows = look(place, act)
        except OSError as error:
            print('kit-settle: %s could not be looked at: %s' % (place, error), file=sys.stderr)
            failed = 1
            continue
        for row in rows:
            print('\t'.join(row))
    return 4 if failed else 0


# --- settle ---------------------------------------------------------------------------------------------

def check(kit_home, record, copy, repo, base):
    """The proof alone, on the copy where it is: ('saved', ''), ('unsaved', why) or ('error', why)."""
    copy, record, repo = os.path.abspath(copy), os.path.abspath(record), repo and os.path.abspath(repo)
    if os.path.islink(copy) or not os.path.isdir(copy):
        return 'error', 'no copy at %s (a folder is expected there)' % copy
    try:
        with Work(kit_home) as work:
            patch_still(record, prove(kit_home, record, copy, repo, base, work))
    except Unsaved as error:
        return 'unsaved', str(error)
    except (Trouble, Stopped, OSError) as error:
        return 'error', one_line(error)
    return 'saved', ''


def seals_of(taken):
    """retained.tree_seals of a copy that is taken aside. Unsaved when a folder in it is on another file
    system (a mount point: never entered, so nothing in it is checked, saved or deleted, and the copy stays
    whole); Trouble when it cannot be read all the way down."""
    try:
        return retained.tree_seals(taken.q_fd, taken.entry)
    except OSError as error:
        if error.errno == errno.EXDEV:
            raise Unsaved(one_line(error.strerror))
        raise Trouble('the copy could not be read all the way down (%s)' % one_line(error.strerror or error))


def judge(kit_home, record, taken, repo, base):
    """Steps 2 and 3 on a copy that is taken aside. Returns, when its work is proven to be in the patch and
    what the patch cannot hold is saved, what the copy looked like at the last look (retained.tree_seals):
    the only thing that may then be deleted. Raises BusyNow, Unsaved, Trouble or Stopped otherwise."""
    state, why = busy(taken.path)   # a process that got in before the move shows here; none can after it
    if state == 'busy':
        raise BusyNow(why)
    if state != 'idle':
        raise Trouble(why)
    before = seals_of(taken)
    with Work(kit_home) as work:
        patch = prove(kit_home, record, taken.path, repo, base, work)
        taken.check_same()
        commits = commits_beyond(taken.path, repo, base, work)
        try:
            workspace_files.save_leftovers(record, taken.path, workspace_files.base_paths(repo, base),
                                           commits=commits, origin=taken.origin, waiting=stop_check)
        except workspace_files.Unsavable as error:
            raise Unsaved(one_line(error))
        except (workspace_files.Unavailable, OSError) as error:
            raise Trouble('its work is in build.patch, but its leftover files could not be saved: %s' % one_line(error))
        patch_still(record, patch)
        stop_check()
    # Everything above read the copy at some moment after `before`. It was all about this copy as it is now
    # only if nothing was added, removed or written in between (review 3, finding 4). The cost: every entry
    # of the copy is looked at (lstat) twice more, as often as lsof does. A change means something is still
    # at work in the copy, seen or not: that is "busy" (try again later), and the next settle judges the
    # copy as it then is.
    after = seals_of(taken)
    changed = retained.first_difference(before, after)
    if changed is not None:
        raise BusyNow('something in the copy changed while it was being checked (in %s), so a process may still be writing in it'
                      % ('its top folder' if changed == '.' else one_line(changed)))
    return after


def settle(kit_home, record, copy, repo, base):
    """('deleted', ''), ('unsaved', why), ('busy', why) or ('error', why). See the top of this file."""
    copy, record, repo = os.path.abspath(copy), os.path.abspath(record), repo and os.path.abspath(repo)
    parent_path, name = os.path.split(copy)
    if name in ('', '.', '..'):
        return 'error', 'no copy is named by %s' % copy
    try:
        parent_fd = os.open(parent_path, NOFOLLOW_DIR)
    except OSError as error:
        return 'error', 'no copy at %s (%s)' % (copy, error.strerror)
    try:
        try:
            left = look(parent_path, True)   # what an earlier settle here left: put back, so it can be settled now
        except OSError:
            left = []
        seen = lstat(name, parent_fd)
        if seen is None or not stat.S_ISDIR(seen.st_mode):
            mine = ['%s (%s)' % (row[1], row[0]) for row in left if row[2] == copy]
            return 'error', 'no copy at %s (a folder is expected there)%s' % (
                copy, '; in quarantine next to it: ' + ', '.join(mine) if mine else '')
        try:
            state, why = busy(copy)
            if state != 'idle':
                return ('busy' if state == 'busy' else 'error'), why
            taken = Taken(parent_fd, parent_path, name, record, repo, base)
        except (Trouble, Stopped) as error:
            return 'error', str(error)
        try:
            seals = judge(kit_home, record, taken, repo, base)
            taken.mark_deleting()
        except Exception as error:
            if isinstance(error, BusyNow):
                outcome = 'busy', str(error)
            elif isinstance(error, Unsaved):
                outcome = 'unsaved', str(error)
            elif isinstance(error, Trouble):
                outcome = 'error', str(error)
            elif isinstance(error, Stopped):
                outcome = 'error', '%s before the copy was shown to be saved' % error
            elif isinstance(error, OSError):
                outcome = 'error', 'settle failed (%s)' % one_line(error.strerror or error)
            else:
                outcome = 'error', 'settle failed (%s)' % one_line(repr(error))
            if not taken.put_back():
                return 'error', '%s; it could not be put back under its old name, so the copy is in %s' % (outcome[1], taken.path)
            return outcome
        try:
            taken.delete(seals)
        except OSError as error:
            return 'error', 'its work is saved, but deleting it did not finish (%s); what is left is in %s' % (
                one_line(error.strerror or error), taken.path)
        return 'deleted', ''
    finally:
        os.close(parent_fd)


def usage():
    print('usage: settle.py settle|check KIT_HOME RECORD COPY REPO BASE | quarantined|recover KIT_HOME [DIR...] | '
          'busy COPY | remove PARENT NAME', file=sys.stderr)
    return 2


def main(argv):
    command, args = (argv[0], argv[1:]) if argv else ('', [])
    if command in ('settle', 'check') and len(args) == 5:
        stop_on_signals()
        try:
            state, why = (settle if command == 'settle' else check)(*args)
        except Exception as error:   # whatever went wrong, the caller gets one of the answers
            state, why = 'error', 'settle failed (%s)' % one_line(repr(error))
        print('%s: %s' % (state, one_line(why)) if why else state)
        return EXIT[state]
    if command in ('quarantined', 'recover') and len(args) >= 1:
        return report(args[0], args[1:], command == 'recover')
    if command == 'busy' and len(args) == 1:
        try:
            state, why = busy(os.path.abspath(args[0]))
        except Exception as error:
            state, why = 'unknown', 'the look for processes failed (%s)' % one_line(repr(error))
        print('%s: %s' % (state, one_line(why)) if why else state)
        return 0
    if command == 'remove' and len(args) == 2 and args[1] not in ('', '.', '..') and '/' not in args[1]:
        try:
            fd = os.open(args[0], NOFOLLOW_DIR)
            try:
                retained.delete_tree(fd, args[1], True)
            finally:
                os.close(fd)
        except OSError as error:
            print('kit-settle: could not delete %s: %s' % (os.path.join(args[0], args[1]), error), file=sys.stderr)
            return 4
        return 0
    return usage()


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
