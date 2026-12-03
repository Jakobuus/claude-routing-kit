#!/usr/bin/env python3
"""Prove that a build copy's work is saved, then delete that very copy.
settle KIT_HOME RECORD COPY REPO BASE: deleted (0), unsaved (10), busy (11), error (4).
check takes the same arguments without moving, saving or deleting: saved (0), unsaved (10), error (4).
quarantined|recover KIT_HOME [DIR...] report or recover through quarantine.
busy COPY reports idle, busy or unknown for this user's processes; remove PARENT NAME deletes
kit disposable folders. Settle checks processes before and after taking the copy aside;
builders add no second process check. Unknown keeps. --check does not query processes.
The proof checks build.patch against BASE, stages the copy again and compares patch bytes, refuses
unsaved index/ref/stash/submodule work, and saves leftover files and commits. Tree seals before and
after the proof must match, except for contents of identity-bound skipped folders. The exact base
is fetched by id when needed, even on no branch. Leftovers and their folders are fsynced before
deletion. Only that proof's seal permits automatic deletion. Reflog-only and
ORIG_HEAD history is deliberately not saved. Signals are acted on between steps; any failure before
deletion puts the whole copy back through quarantine's atomic no-replace move (Python 3.9, stdlib only).
"""
import sys
sys.dont_write_bytecode = True   # before the kit's own modules are loaded: nothing is written beside them

import errno
from functools import partial
import hashlib
import os
import re
import shutil
import signal
import stat
import subprocess
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import quarantine
import in_use
import safe_fs
import workspace_files
import hardened_git

NOFOLLOW_DIR = safe_fs.NOFOLLOW_DIR
EXPORT_SH = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'export.sh')
EXIT = {'deleted': 0, 'saved': 0, 'unsaved': 10, 'busy': 11, 'error': 4}
MATCH_LOST = 'the copy no longer matches build.patch (staging it again gives a different patch, or fails)'
GIT_UNREAD = "the copy's .git cannot be read, so it cannot be shown to hold no work of its own"
# Limits for questions to the copy's .git: an include may name a pipe. Bundle creation gets longer.
# hardened_git kills the whole process group when a question times out.
COPY_GIT_SECONDS, COPY_BUNDLE_SECONDS = 120, 900
EMPTY_BLOBS = ('e69de29bb2d1d6434b8b29ae775ad8c2e48c5391', '473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813')


class Unsaved(Exception):
    """The work in the copy is not shown to be in the patch (the proof failed, or could not be made)."""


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
    it may take; after that its whole group is killed and status 124 reports the timeout."""
    stop_check()
    proc = subprocess.Popen(argv, cwd='/', env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, start_new_session=True)
    RUNNING.append(proc.pid)
    timed_out = False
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
            err += ('\n%s timed out after %s seconds' % (os.path.basename(argv[0]), limit)).encode()
            timed_out = True
    finally:
        RUNNING.remove(proc.pid)
    stop_check()
    return 124 if timed_out else proc.returncode, out, err


def git(args, limit=None):
    done = hardened_git.inspect(None, args, timeout=limit, runner=run)
    return done.returncode, done.stdout


def git_ok(args):
    return git(args)[0] == 0


busy = partial(in_use.below, runner=run)  # preserve settle's signal handling for its child process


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


def base_clone(repo, base, work):
    """A private clone with the exact base readable, including on reuse.

    An unreferenced source commit is absent from a --no-local clone: fetch it
    by id with the same hardened operation as staging, then verify again.
    """
    clone = os.path.join(work, 'verify')
    unavailable = Unsaved('the base commit is not available in %s' % repo)
    if not os.path.isdir(clone):
        done = hardened_git.clone_from(repo, clone, args=['--no-checkout', '--quiet'], runner=run)
        if done.returncode != 0:
            raise OSError('clone failed: %s' % one_line(done.stderr.decode(errors='replace') or 'exit %s' % done.returncode))
    if not git_ok(['-C', clone, 'cat-file', '-e', base + '^{commit}']):
        done = hardened_git.fetch_commit(repo, clone, base, runner=run)
        if done.returncode != 0:
            raise OSError('fetch failed: %s' % one_line(done.stderr.decode(errors='replace') or 'exit %s' % done.returncode))
    if not git_ok(['-C', clone, 'cat-file', '-e', base + '^{commit}']):
        raise unavailable
    return clone


def patch_applies(repo, base, patch, work):
    """True when PATCH applies to BASE of REPO, checked in the throwaway clone."""
    clone = base_clone(repo, base, work)
    return (clone is not None and git_ok(['-C', clone, 'read-tree', base])
            and git_ok(['-C', clone, 'apply', '--cached', '--check', patch]))


def staged_again(kit_home, record, copy, repo, base, out, skipped=()):
    """Stage the copy again, exactly as a build's patch is made (the one implementation, in export.sh), into
    OUT. True when that worked. Unsaved when a submodule entry differs from BASE: the staging says so in a
    file of its own, because the patch, made with submodules ignored, never would (review 3, finding 7)."""
    script = '. "$1"; run_build_patch_fresh "$2" "$3" "$4" "$5" "$6" "$7" "$8"'
    env = dict(os.environ, ROUTING_KIT_HOME=kit_home)
    gitlinks = out + '.gitlinks'
    skip_file = out + '.skip'
    with open(skip_file, 'wb') as listed:
        listed.write(b''.join(os.fsencode(rel) + b'\0' for rel in skipped))
    code, _, _ = run([shutil.which('bash') or '/bin/bash', '-c', script, '_', EXPORT_SH, copy, repo, base, out, record, gitlinks, skip_file], env=env)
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
    """(status, stdout) from the copy, transport denied; bundles get the longer time limit."""
    return lambda *args: git(['--git-dir', os.path.join(copy, '.git')] + list(args),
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
    clone = base_clone(repo, base, work)
    if clone is None or not git_ok(['-C', clone, 'bundle', 'verify', bundle]):
        raise failed
    code, out = git(['-C', clone, 'bundle', 'list-heads', bundle])
    if code != 0:
        raise failed
    refs = ['+refs/*:refs/kit-copy/refs/*']
    if any(line.split(None, 1)[1:] == ['HEAD'] for line in out.decode('utf-8', 'replace').splitlines()):
        refs.append('+HEAD:refs/kit-copy/HEAD')
    # The bundle is a local file just written in our private verification folder.
    if hardened_git.fetch_commit(bundle, clone, refs, runner=run).returncode != 0:
        raise failed
    code, out = git(['-C', clone, 'rev-list', '--objects', '--glob=refs/kit-copy/', '--not', base, '--'])
    if code != 0 or object_ids(out) != wanted:
        raise failed
    return bundle, count


def prove(kit_home, record, copy, repo, base, work, skipped=None):
    """Unsaved unless the work in the folder COPY is in RECORD/build.patch. Returns the private copy of the
    patch that was checked (in WORK), for patch_still."""
    if not repo or not os.path.isdir(repo) or not re.fullmatch(r'[0-9A-Fa-f]{7,64}', base or ''):
        raise Unsaved('build.patch cannot be checked (no repo or base commit)')
    patch = os.path.join(work, 'build.patch')
    copy_patch(record, patch)
    clone = base_clone(repo, base, work)   # empty patches and their commit bundles need the base too
    if skipped is None:
        skipped = workspace_files.regen_dirs(copy, workspace_files.base_paths(clone, base))
    if os.path.getsize(patch) and not patch_applies(repo, base, patch, work):
        raise Unsaved('build.patch does not apply to the base commit')
    again = os.path.join(work, 'again.patch')
    if not staged_again(kit_home, record, copy, repo, base, again, skipped) or not same_bytes(patch, again):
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
            raise quarantine.Trouble('no scratch folder could be made in %s (%s)' % (self.kit_home, error.strerror))
        return self.path

    def __exit__(self, *exc):
        try:
            fd = os.open(self.kit_home, os.O_RDONLY | os.O_DIRECTORY)
            try:
                safe_fs.delete_disposable(fd, os.path.basename(self.path), True)
            finally:
                os.close(fd)
        except OSError:
            pass
        return False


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
    except (quarantine.Trouble, Stopped, OSError) as error:
        return 'error', one_line(error)
    return 'saved', ''


def seals_of(taken, skipped):
    """safe_fs.tree_seals of a copy that is taken aside. Unsaved when a folder in it is on another file
    system (a mount point: never entered, so nothing in it is checked, saved or deleted, and the copy stays
    whole); quarantine.Trouble when it cannot be read all the way down."""
    try:
        return safe_fs.tree_seals(taken.q_fd, taken.entry, skipped)
    except OSError as error:
        if error.errno == errno.EXDEV:
            raise Unsaved(one_line(error.strerror))
        raise quarantine.Trouble('the copy could not be read all the way down (%s)' % one_line(error.strerror or error))


def judge(kit_home, record, taken, repo, base):
    """Steps 2 and 3 on a copy that is taken aside. Returns, when its work is proven to be in the patch and
    what the patch cannot hold is saved, what the copy looked like at the last look (safe_fs.tree_seals):
    the only thing that may then be deleted. Raises BusyNow, Unsaved, quarantine.Trouble or Stopped otherwise."""
    state, why = busy(taken.path)   # a process that got in before the move shows here; none can after it
    if state == 'busy':
        raise BusyNow(why)
    if state != 'idle':
        raise quarantine.Trouble(why)
    with Work(kit_home) as work:
        clone = base_clone(repo, base, work)
        exported = workspace_files.base_paths(clone, base)
        skipped = {rel: safe_fs.folder_identity(os.lstat(os.path.join(taken.path, rel)))
                   for rel in workspace_files.regen_dirs(taken.path, exported)}
        taken.skipped = skipped
        before = seals_of(taken, skipped)
        patch = prove(kit_home, record, taken.path, repo, base, work, skipped)
        taken.check_same()
        commits = commits_beyond(taken.path, repo, base, work)
        try:
            workspace_files.save_leftovers(record, taken.path, exported,
                                           commits=commits, origin=taken.origin, waiting=stop_check, skipped=skipped)
        except workspace_files.Unsavable as error:
            raise Unsaved(one_line(error))
        except (workspace_files.Unavailable, OSError) as error:
            raise quarantine.Trouble('its work is in build.patch, but its leftover files could not be saved: %s' % one_line(error))
        patch_still(record, patch)
        stop_check()
    # Everything above read the copy at some moment after `before`. It was all about this copy as it is now
    # only if nothing was added, removed or written in between (review 3, finding 4). The cost: every entry
    # of the copy is looked at (lstat) twice more, as often as lsof does. A change means something is still
    # at work in the copy, seen or not: that is "busy" (try again later), and the next settle judges the
    # copy as it then is.
    after = seals_of(taken, skipped)
    changed = safe_fs.first_difference(before, after)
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
            left = quarantine.look(parent_path, True)   # what an earlier settle here left: put back, so it can be settled now
        except OSError:
            left = []
        seen = quarantine.lstat(name, parent_fd)
        if seen is None or not stat.S_ISDIR(seen.st_mode):
            mine = ['%s (%s)' % (row[1], row[0]) for row in left if row[2] == copy]
            return 'error', 'no copy at %s (a folder is expected there)%s' % (
                copy, '; in quarantine next to it: ' + ', '.join(mine) if mine else '')
        try:
            state, why = busy(copy)
            if state != 'idle':
                return ('busy' if state == 'busy' else 'error'), why
            taken = quarantine.Taken(parent_fd, parent_path, name, record, repo, base)
        except (quarantine.Trouble, Stopped) as error:
            return 'error', str(error)
        try:
            seals = judge(kit_home, record, taken, repo, base)
            taken.mark_deleting()
        except Exception as error:
            if isinstance(error, BusyNow):
                outcome = 'busy', str(error)
            elif isinstance(error, Unsaved):
                outcome = 'unsaved', str(error)
            elif isinstance(error, quarantine.Trouble):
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
            taken.delete_sealed(seals, taken.skipped)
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
        return quarantine.report(args[0], args[1:], command == 'recover')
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
                safe_fs.delete_disposable(fd, args[1], True)
            finally:
                os.close(fd)
        except OSError as error:
            print('kit-settle: could not delete %s: %s' % (os.path.join(args[0], args[1]), error), file=sys.stderr)
            return 4
        return 0
    return usage()


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
