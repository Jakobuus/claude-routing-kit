#!/usr/bin/env python3
"""kit-tidy's logic: gather the facts about every kept workspace and every run record, ask
lib/tidy_policy.py what to do, and do it. Nothing here decides; it only looks, asks and acts.

  tidy.py run KIT_HOME [--dry-run]                    tidy once; one line per action, then a summary line
  tidy.py list KIT_HOME [--repo PATH] [--needs-look]  what `kit-retained list` shows
  tidy.py status KIT_HOME                             rewrite cache/kept-copies.status from what is there

Exit 0; 4 when something that should have been deleted could not be, or kit-settle reported an error.

The rule everything here follows: a copy whose work is not provably in a checked patch is never deleted
automatically. Nothing in this file deletes a workspace. The one thing it can do to one is run bin/kit-settle
on it (lib/settle.py: the copy is taken aside, its work proven to be in the run's patch, and that very
folder deleted) and read the one line that answers. Only the answer `deleted` means a copy is gone; notes,
class hints, ages and marker files decide whether to try, never whether to delete.

What a run does, in this order:
  1. kit-settle --recover: what a settle that was killed left in quarantine is put back, whole, where
     its name is free. It deletes nothing; a copy whose deletion had begun (partial) is left for a person.
  2. Kept workspaces ($KIT_HOME/retained): each one the policy says to settle is settled, one at a time.
     deleted: its note goes (its leftover files and commits are in the run's record, in leftovers*). unsaved: its note is rewritten to say so, and it is not tried again by
     itself (each try stages the whole copy; a person looks first). busy: tried again next time. error:
     left as it is, counted as needing a look for this run; the run exits 4. A note whose folder is gone
     (a person settled the copy by hand) is removed when it is over 24 hours old and nothing in quarantine
     is listed for it.
  3. Run records ($KIT_HOME/runs): one that ended 30 days ago (and has no newer file) is deleted. It is first taken out of runs
     into a private folder (cache/tidy-records, with a note of what it is), looked at again there, and only
     then deleted, through descriptors; if anything protective changed it is moved back. The branch the
     kit created for the run goes only after the record is gone, and only when it is still exactly what the
     kit made. A record whose patch is in its repo loses its saved leftovers (the folders and listings
     leftovers*, in every place) and that branch sooner; never a commits bundle (leftovers*-commits.bundle:
     the only copy of commits the patch does not hold), which goes with the record at 30 days.
  4. cache/kept-copies.status is rewritten: how many workspaces need a look and how much disk they hold.

With --dry-run nothing is written anywhere and nothing is run that writes: kit-settle is only asked what
is in quarantine, git is only asked what it can answer without an index of its own.

What needs a look (survey; the same list for the status file, `kit-retained list`, kit-doctor and a run):
  - a kept copy the policy answers needs_look for;
  - a copy still in its run folder whose run kept it on purpose or cannot finish;
  - what kit-settle lists in quarantine as stranded, partial or unknown;
  - a copy in a run folder whose manifest cannot be read, with no live owner, over 24 hours old;
  - a folder an earlier version of the kit left in retained/.trash or retained/.verified.

Whenever anything cannot be told (an unreadable note or manifest, a missing record, a failed git call) the
answer is keep. Git is only ever asked with no hooks and no config but the repo's own; the repo's index,
working tree and HEAD are never touched. Python 3.9, standard library only.
"""
import calendar
import dataclasses
import hashlib
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import tempfile
import time
from typing import Optional

LIB = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, LIB)
import retained
import tidy_policy as policy
import workspace_files
from tidy_policy import RecordFacts, RunCopyFacts, WorkspaceFacts

NOFOLLOW_DIR = retained.NOFOLLOW_DIR
KIT_SETTLE = os.path.join(os.path.dirname(LIB), 'bin', 'kit-settle')
STATUS = 'kept-copies.status'
ASIDE = 'tidy-records'              # in $KIT_HOME/cache: never in runs, where every folder is taken for a run
OLD_QUARANTINE = ('.trash', '.verified')   # what kit-retained used before it took copies aside as settle does
GIT_TIMEOUT = 120
PATCH_LIMIT = 64 << 20
# The branch namespaces the kit creates build results in. A manifest lies in the run folder, which an agent
# can write: a branch it names anywhere else, or one that is another run's, is not this run's, whatever
# commit is written next to it.
KIT_BRANCHES = ('kit-codex/', 'kit-gemini/')


def droppable_leftovers(entries):
    """The names among ENTRIES a merged patch frees: the saved files and the listing of every place
    (leftovers, leftovers.txt, leftovers-2, leftovers-2.txt ...). Never a commits bundle
    (leftovers-commits.bundle): it is the only copy of commits that were not in the patch."""
    found = []
    for entry in entries:
        match = workspace_files.PLACE_NAME.fullmatch(entry)
        if match and match.group(2) != workspace_files.BUNDLE_SUFFIX:
            found.append(entry)
    return sorted(found)


def one_line(text):
    return ' '.join(str(text).split())


# --- reading, without following links -----------------------------------------------------------------

def read_plain(dir_fd, name, limit=1 << 20):
    """(state, bytes) for the file NAME directly in DIR_FD. 'ok' with its whole content; 'missing' when
    nothing has that name; 'unreadable' for everything else: a link, a folder, a pipe (opened without
    waiting for a writer), a file that cannot be opened or read, one longer than LIMIT, one that changed
    while it was read. A part of a file is never returned as if it were the file."""
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    except FileNotFoundError:
        return 'missing', b''
    except OSError:
        return 'unreadable', b''
    try:
        first = os.fstat(fd)
        if not stat.S_ISREG(first.st_mode) or first.st_size > limit:
            return 'unreadable', b''
        chunks, size = [], 0
        while size <= limit:
            chunk = os.read(fd, min(1 << 20, limit + 1 - size))
            if not chunk:
                break
            chunks.append(chunk)
            size += len(chunk)
        last = os.fstat(fd)
        if size != first.st_size or (last.st_size, last.st_mtime_ns) != (first.st_size, first.st_mtime_ns):
            return 'unreadable', b''
        return 'ok', b''.join(chunks)
    except OSError:
        return 'unreadable', b''
    finally:
        os.close(fd)


def write_new(dir_fd, name, data, mode=0o644, sync=False):
    """Write NAME in DIR_FD as a new file under its own name, then rename it into place: never through a
    link that may be sitting at NAME. SYNC: on disk before it has its name."""
    tmp = '.%s.%d' % (name, os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode, dir_fd=dir_fd)
    try:
        try:
            os.write(fd, data)
            if sync:
                os.fsync(fd)
        finally:
            os.close(fd)
        os.rename(tmp, name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
        if sync:
            os.fsync(dir_fd)
    except OSError:
        forget(dir_fd, tmp)
        raise


def forget(dir_fd, *names):
    for name in names:
        try:
            os.unlink(name, dir_fd=dir_fd)
        except OSError:
            pass


def kind(dir_fd, name):
    """The file type bits of NAME in DIR_FD (links not followed); None when nothing has that name."""
    try:
        return stat.S_IFMT(os.lstat(name, dir_fd=dir_fd).st_mode)
    except OSError:
        return None


def open_runs(kit_home):
    try:
        return os.open(os.path.join(kit_home, 'runs'), NOFOLLOW_DIR)
    except OSError:
        return None


def open_run(runs_fd, name):
    """A descriptor for a run record (a real folder directly in runs), or None."""
    try:
        if kind(runs_fd, name) != stat.S_IFDIR:
            return None
        return os.open(name, NOFOLLOW_DIR, dir_fd=runs_fd)
    except OSError:
        return None


def manifest_of(run_fd):
    """(state, fields) of a run's manifest.json. 'none': there is no manifest (normal for a direct build);
    'ok': it is a JSON object, FIELDS; 'unknown': something is there that is a link, unreadable, empty or
    not a JSON object, so nothing it would have said is known."""
    state, text = read_plain(run_fd, 'manifest.json')
    if state == 'missing':
        return 'none', {}
    if state != 'ok':
        return 'unknown', {}
    try:
        value = json.loads(text.decode('utf-8'))
    except ValueError:
        return 'unknown', {}
    return ('ok', value) if isinstance(value, dict) else ('unknown', {})


def text_field(manifest, key):
    value = manifest.get(key)
    return value if isinstance(value, str) else ''


def owner(run_fd):
    """The process owner.pid names: 'none' (no such file), 'alive', 'dead', or 'unknown' (something is
    there that is not a plain file holding one process id)."""
    state, text = read_plain(run_fd, 'owner.pid', 64)
    if state == 'missing':
        return 'none'
    pid = text.decode('ascii', 'replace').strip() if state == 'ok' else ''
    if not re.fullmatch(r'[0-9]{1,9}', pid) or int(pid) <= 1:
        return 'unknown'
    try:
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return 'dead'
    except OSError:
        return 'alive'  # not ours to signal, but it exists
    return 'alive'


def age_of(run_fd, entries, manifest, now):
    """Seconds since the run ended: the later of the manifest's ended time and the newest of the folder's
    own direct entries, so a wrong or early `ended` cannot make a record look older than its files are
    (the `merged` mark, written by a tidy, does not count). Either one alone when only one exists. None
    when unknown."""
    ended = text_field(manifest, 'ended')
    at = None
    if re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ', ended):
        try:
            at = calendar.timegm(time.strptime(ended, '%Y-%m-%dT%H:%M:%SZ'))
        except ValueError:
            at = None
        if at is None or at > now:
            return None
    newest = None
    for entry in entries:
        if entry == 'merged':
            continue
        try:
            mtime = os.lstat(entry, dir_fd=run_fd).st_mtime
        except OSError:
            return None
        newest = mtime if newest is None else max(newest, mtime)
    if newest is not None and int(newest) > now:      # (whole seconds: a file made in this second is not the future)
        return None
    latest = [moment for moment in (at, newest) if moment is not None]
    return int(now - max(latest)) if latest else None


def settling(run_fd, entries):
    """True unless the record has no .settling, or an empty one: anything else may be a copy in quarantine."""
    if '.settling' not in entries:
        return False
    try:
        fd = os.open('.settling', NOFOLLOW_DIR, dir_fd=run_fd)
    except OSError:
        return True
    try:
        return bool(os.listdir(fd))
    except OSError:
        return True
    finally:
        os.close(fd)


# --- git, asked carefully -------------------------------------------------------------------------------

def git(repo, *args, **kwargs):
    """Run git in REPO with nothing from the host: no system or global config, no hooks, no fsmonitor, no
    optional locks. Returns the finished process, or None when git could not be run at all."""
    env = {'PATH': '/usr/bin:/bin', 'HOME': '/nonexistent', 'GIT_CONFIG_NOSYSTEM': '1',
           'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_OPTIONAL_LOCKS': '0'}
    env.update(workspace_files.READ_ONLY_GIT)
    env.update(kwargs.get('env') or {})
    try:
        return subprocess.run(['git', '-c', 'core.hooksPath=/dev/null', '-c', 'core.fsmonitor=false',
                               *workspace_files.NO_TRANSPORT, '-C', repo] + list(args), cwd='/', env=env,
                              input=kwargs.get('input'), stdin=None if kwargs.get('input') is not None else subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=GIT_TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return None


def git_out(repo, *args):
    done = git(repo, *args)
    if done is None or done.returncode != 0:
        return None
    return done.stdout.decode('utf-8', 'replace').strip()


def is_repo_path(repo):
    return bool(repo) and os.path.isabs(repo) and os.path.isdir(repo)


def head_of(repo):
    return git_out(repo, 'rev-parse', '--verify', '-q', 'HEAD^{commit}')


def patch_reverses_on(repo, commit, patch):
    """True when PATCH (bytes) applies in reverse to the tree of COMMIT: its changes are all there. Checked
    in a temporary index of its own; the repo's index, working tree and HEAD are not touched."""
    try:
        scratch = tempfile.mkdtemp(prefix='kit-merged-check-')  # the system temp folder: not the repo, not the kit home
    except OSError:
        return False
    try:
        env = {'GIT_INDEX_FILE': os.path.join(scratch, 'index')}
        read = git(repo, 'read-tree', commit, env=env)
        if read is None or read.returncode != 0:
            return False
        done = git(repo, 'apply', '--cached', '--reverse', '--check', '-', env=env, input=patch)
        return done is not None and done.returncode == 0
    finally:
        try:
            for leftover in os.listdir(scratch):
                os.unlink(os.path.join(scratch, leftover))
            os.rmdir(scratch)
        except OSError:
            pass


class Merged:
    """Whether a run's patch is already in its repo: True, False, or (in a dry run only) None for "git would
    have to be asked with an index of its own, which a dry run does not make".

    It is a heuristic about a patch, and all it ever frees is a record's leftovers/ and the kit's own branch;
    it never touches a workspace. What counts as merged: the whole of build.patch was read (not empty, not
    over the size limit, not changed while it was read) and it applies in reverse to the repo's HEAD. A yes
    is remembered in the record's `merged` file, and believed again only while that file names the same
    repo, the same patch (sha256) and a commit that is still in HEAD's history. Everything that cannot be
    told is no."""

    def __init__(self, dry_run):
        self.dry_run, self.known = dry_run, {}

    def __call__(self, run, run_fd, repo):
        if run not in self.known:
            self.known[run] = self.ask(run_fd, repo)
        return self.known[run]

    def ask(self, run_fd, repo):
        if not is_repo_path(repo):
            return False
        state, patch = read_plain(run_fd, 'build.patch', PATCH_LIMIT)
        if state != 'ok' or not patch:
            return False  # no patch, an empty one ("no changes"), or one that was not read whole: never merged
        head = head_of(repo)
        if head is None:
            return False
        mark = {'repo': os.path.realpath(repo), 'patch_sha256': hashlib.sha256(patch).hexdigest()}
        if self.remembered(run_fd, repo, mark):
            return True
        if self.dry_run:
            return None
        if not patch_reverses_on(repo, head, patch):
            return False
        try:
            write_new(run_fd, 'merged', (json.dumps(dict(mark, commit=head), sort_keys=True) + '\n').encode())
        except OSError:
            pass
        return True

    def remembered(self, run_fd, repo, mark):
        state, text = read_plain(run_fd, 'merged', 4096)
        if state != 'ok':
            return False
        try:
            value = json.loads(text.decode('utf-8'))
        except ValueError:
            return False   # a mark from before it named its repo and patch (a bare commit id) says nothing
        if not isinstance(value, dict) or any(value.get(key) != mark[key] for key in mark):
            return False
        commit = value.get('commit')
        if not isinstance(commit, str) or not re.fullmatch(r'[0-9a-f]{40,64}', commit):
            return False
        done = git(repo, 'merge-base', '--is-ancestor', commit, 'HEAD')
        return done is not None and done.returncode == 0


# --- the kit's own branch ----------------------------------------------------------------------------------

def recorded_branch(manifest, run):
    """(repo, ref, commit): the branch this run's manifest says the kit created, with the commit the kit
    created for it; None when the manifest does not say both (every run from before the kit recorded the
    commit, and every branch that already existed), or names any branch but this run's own: exactly
    kit-codex/<run folder> or kit-gemini/<run folder>, then at most - and digits (the suffix the builder
    adds when the name was taken). No name is ever guessed."""
    repo, branch, commit = (text_field(manifest, key) for key in ('repo', 'branch', 'branch_commit'))
    if not repo or not os.path.isabs(repo) or not re.fullmatch(r'[0-9a-f]{40}([0-9a-f]{24})?', commit):
        return None
    if not any(re.fullmatch(re.escape(prefix + run) + r'(-[0-9]+)?', branch) for prefix in KIT_BRANCHES):
        return None
    if (not re.fullmatch(r'[A-Za-z0-9._/-]+', branch)
            or '..' in branch or '//' in branch or branch.endswith(('/', '.', '.lock'))):
        return None
    return repo, 'refs/heads/' + branch, commit


def branch_state(repo, ref, commit):
    """('ours', ''): REF exists in REPO, its tip is exactly COMMIT, and no worktree has it checked out.
    ('gone', ''): the repo has no such ref. ('left', why): anything else, and anything that cannot be told,
    a ref that is a symbolic ref included (it points at another branch, which is not the kit's to delete)."""
    if not os.path.isdir(repo):
        return 'left', 'its repo is not there'
    symbolic = git(repo, 'symbolic-ref', '-q', ref)
    if symbolic is None or symbolic.returncode not in (0, 1):
        return 'left', 'it cannot be read'
    if symbolic.returncode == 0:
        return 'left', 'it is a symbolic ref'
    done = git(repo, 'rev-parse', '--verify', '-q', ref)
    if done is None or done.returncode not in (0, 1):
        return 'left', 'it cannot be read'
    tip = done.stdout.decode('ascii', 'replace').strip()
    if done.returncode == 1:
        return ('gone', '') if not tip else ('left', 'it cannot be read')
    if tip != commit:
        return 'left', 'its tip is no longer the commit the kit made'
    trees = git_out(repo, 'worktree', 'list', '--porcelain')
    if trees is None:
        return 'left', 'the worktrees cannot be read'
    if ('branch ' + ref) in trees.splitlines():
        return 'left', 'it is checked out'
    return 'ours', ''


def drop_branch(repo, ref, commit):
    """Delete REF when it is still exactly what the kit made, with git's compare-and-delete: a tip that
    moves in between is left, and a ref that became a symbolic ref in between is deleted itself, never what
    it points at (--no-deref). Returns (state, why): 'dropped', 'gone' or 'left'."""
    state, why = branch_state(repo, ref, commit)
    if state != 'ours':
        return state, why
    done = git(repo, 'update-ref', '--no-deref', '-d', ref, commit)
    if done is None or done.returncode != 0:
        return 'left', 'it could not be deleted (it changed meanwhile)'
    return 'dropped', ''


# --- kit-settle: the only thing that deletes a workspace -------------------------------------------------

ANSWERS = {'deleted': 0, 'unsaved': 10, 'busy': 11, 'error': 4}
STATES = ('settling', 'stranded', 'partial', 'unknown')   # what kit-settle --quarantined says; any other is unreadable


def kit_settle(kit_home, *args):
    """Run bin/kit-settle: (exit status, the lines it printed); (None, []) when it could not be run."""
    try:
        done = subprocess.run([KIT_SETTLE] + list(args), cwd='/', env=dict(os.environ, ROUTING_KIT_HOME=kit_home),
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError:
        return None, []
    return done.returncode, done.stdout.decode('utf-8', 'replace').splitlines()


def read_answer(code, lines):
    """(state, why) from a settle's exit status and output. Only one line, one of the four answers, with
    the status that belongs to it, is an answer; everything else is an error, and never `deleted`."""
    if len(lines) == 1:
        word, sep, why = lines[0].partition(': ')
        if ANSWERS.get(word) == code and (word == 'deleted') != bool(sep):
            return word, why
    return 'error', 'kit-settle gave no answer that can be read (exit %s)' % code


@dataclasses.dataclass(frozen=True)
class Quarantined:
    """One line of kit-settle --quarantined."""
    state: str
    path: str
    was: str
    record: str
    since: Optional[int]
    why: str


def quarantine(kit_home, act):
    """What settle has in quarantine: (entries, kept_read, all_read). With ACT, kit-settle --recover: what
    can be put back whole is put back first (it deletes nothing); without, kit-settle --quarantined, which
    only reads. KEPT_READ is False when the quarantine next to the kept copies could
    not be read, ALL_READ when any place could not be."""
    flag = '--recover' if act else '--quarantined'
    found, read = {}, []
    for places in ([os.path.join(kit_home, 'retained')], []):
        code, lines = kit_settle(kit_home, flag, *places)
        whole = code == 0
        for line in lines:
            fields = line.split('\t')
            if len(fields) != 6 or fields[0] not in STATES:
                whole = False
                continue
            since = int(fields[4]) if re.fullmatch(r'[0-9]{1,12}', fields[4]) else None
            found[fields[1]] = Quarantined(fields[0], fields[1], fields[2], fields[3], since, fields[5])
        read.append(whole)
    return [found[path] for path in sorted(found)], read[0], read[1]


# --- what is kept, and what of it needs a look -----------------------------------------------------------

@dataclasses.dataclass(frozen=True)
class Target:
    """What kit-settle is called with for a kept copy; '' where it is not known."""
    record: str
    repo: str
    base: str


def hex_commit(text):
    return text if re.fullmatch(r'[0-9A-Fa-f]{7,64}', text or '') else ''


def workspace(kit_home, runs_fd, note, now):
    """(facts, target) for one kept copy, from its note and its run's record. The record is the run folder
    the note's from= names, when it is a plain folder directly in runs that can be opened. Repo and base are
    the note's; a note from before it carried them takes the repo from the run's manifest and the base from
    the record's export-base."""
    checked = retained.plain_seconds(note.get('checked_at', ''), now)
    since = checked if checked is not None else retained.retained_at(note, now)
    run = retained.run_name_of(kit_home, note)
    run_fd = open_run(runs_fd, run) if (run and runs_fd is not None) else None
    repo, base = (note.get('repo') or '').strip(), hex_commit((note.get('base') or '').strip())
    record = ''
    if run_fd is not None:
        try:
            record = os.path.join(kit_home, 'runs', run)
            # An old note (made before notes carried repo= and base=) takes them from the run's manifest and
            # export-base. Those files sit in the run folder, which the agent could write, like build.patch
            # itself: the same known limit lib/export.sh documents for the run folder. Notes written since
            # this change carry both in the note, which is outside the run folder.
            if not repo:
                repo = text_field(manifest_of(run_fd)[1], 'repo')
            if not base:
                state, text = read_plain(run_fd, 'export-base', 200)
                base = hex_commit(text.decode('ascii', 'replace').strip()) if state == 'ok' else ''
        finally:
            os.close(run_fd)
    if not is_repo_path(repo):
        repo = ''
    facts = WorkspaceFacts(retained.copy_class(note), None if since is None else now - since,
                           record=bool(record), repo=bool(repo), base=bool(base))
    return facts, Target(record, repo, base)


def kept_copies(kit_home, root_fd, runs_fd, now):
    """Every kept copy with what the policy says about it: [(name, note, target, action, reason)]."""
    found = []
    for name in retained.copies(root_fd):
        note = retained.read_note(root_fd, name)
        facts, target = workspace(kit_home, runs_fd, note, now)
        found.append((name, note, target) + policy.decide_workspace(facts))
    return found


@dataclasses.dataclass
class Row:
    """One workspace as `kit-retained list` shows it. name: its name in retained; its whole path when it
    is anywhere else. look: it needs a look. since: when it was kept or its run ended (epoch), if known."""
    name: str
    path: str
    where: str
    look: bool
    state: str
    reason: str
    since: Optional[int] = None
    size: int = 0


def retained_rows(kit_home, runs_fd, now, repo):
    try:
        root_fd, root = retained.open_root(kit_home, False, lock=False)
    except OSError:
        return []
    rows = []
    try:
        for name, note, _, action, reason in kept_copies(kit_home, root_fd, runs_fd, now):
            if repo is not None and not retained.same_repo(repo, retained.copy_repo(note, kit_home)):
                continue
            why = note.get('why') or 'no reason recorded'
            if action == policy.NEEDS_LOOK and reason != policy.AGE_UNKNOWN and retained.copy_class(note) != 'unsaved':
                why = '%s (%s)' % (why, reason)   # its note says saved; say what stands in the way
            rows.append(Row(name, os.path.join(root, name), 'retained', action == policy.NEEDS_LOOK,
                            policy.state_label(action, reason), why, retained.retained_at(note, now)))
        for folder in OLD_QUARANTINE if repo is None else ():
            try:
                fd = os.open(folder, NOFOLLOW_DIR, dir_fd=root_fd)
            except OSError:
                continue
            try:
                for entry in sorted(os.listdir(fd)):
                    if kind(fd, entry) == stat.S_IFDIR:
                        path = os.path.join(root, folder, entry)
                        rows.append(Row(path, path, 'old', True, 'needs a look',
                                        'left there by an earlier version of the kit while it was deleting a copy'))
            except OSError:
                pass
            finally:
                os.close(fd)
    finally:
        os.close(root_fd)
    return rows


def run_rows(kit_home, runs_fd, now, repo):
    """The copies still in their run folder that need a look."""
    rows = []
    if runs_fd is None:
        return rows
    try:
        names = sorted(os.listdir(runs_fd))
    except OSError:
        return rows
    for name in names:
        run_fd = open_run(runs_fd, name)
        if run_fd is None:
            continue
        try:
            if kind(run_fd, 'wt') != stat.S_IFDIR:
                continue
            known, manifest = manifest_of(run_fd)
            try:
                age = age_of(run_fd, os.listdir(run_fd), manifest, now)
            except OSError:
                age = None
            action, reason = policy.decide_run_copy(RunCopyFacts(text_field(manifest, 'cleanup'), owner(run_fd) == 'alive',
                                                                 age, known == 'unknown'))
            if action != policy.NEEDS_LOOK:
                continue
            if repo is not None and not retained.same_repo(repo, text_field(manifest, 'repo')):
                continue
            why = one_line(text_field(manifest, 'cleanup_reason') or text_field(manifest, 'kept_why'))[:300]
            path = os.path.join(kit_home, 'runs', name, 'wt')
            rows.append(Row(path, path, 'run', True, 'needs a look', '%s: %s' % (reason, why) if why else reason,
                            None if age is None else now - age))
        finally:
            os.close(run_fd)
    return rows


def usage_of(path, seen):
    try:
        fd = os.open(os.path.dirname(path), NOFOLLOW_DIR)
    except OSError:
        return 0
    try:
        return retained.disk_usage(fd, os.path.basename(path), seen)
    finally:
        os.close(fd)


def survey(kit_home, repo=None, all_sizes=False, quarantined=None):
    """Every kept copy, and every other workspace that needs a look, as rows; kept copies first, by name.
    Reads only. Sizes are disk in use (blocks; a file with several names once across all rows that need a
    look); worked out for the rows that need a look, and for the others too with ALL_SIZES. REPO: only the
    copies of that repo. QUARANTINED: what kit-settle lists, when the caller has just asked."""
    now = int(time.time())
    runs_fd = open_runs(kit_home)
    try:
        rows = retained_rows(kit_home, runs_fd, now, repo) + run_rows(kit_home, runs_fd, now, repo)
    finally:
        if runs_fd is not None:
            os.close(runs_fd)
    if repo is None:
        for entry in quarantine(kit_home, False)[0] if quarantined is None else quarantined:
            if entry.state in ('stranded', 'partial', 'unknown'):
                rows.append(Row(entry.path, entry.path, 'quarantine', True, 'needs a look',
                                entry.why + ('' if entry.was == '-' else ' (it was %s)' % entry.was), entry.since))
    seen = set()
    for row in rows:
        if row.look:
            row.size = usage_of(row.path, seen)
        elif all_sizes:
            row.size = usage_of(row.path, set())
    return rows


def summary(kit_home):
    """(kept copies, workspaces needing a look, the bytes of disk those hold): what the status file, the
    session-start warning, kit-doctor and `kit-retained list` all say."""
    rows = survey(kit_home)
    look = [row for row in rows if row.look]
    return sum(row.where == 'retained' for row in rows), len(look), sum(row.size for row in look)


def kilobytes(size):
    return (size + 1023) // 1024


def gigabytes(size):
    return '%.1f GB' % (size / 1e9)


def list_copies(kit_home, repo=None, needs_look=False):
    rows = survey(kit_home, repo, all_sizes=True)
    now = int(time.time())
    kept = [row for row in rows if row.where == 'retained']
    look = [row for row in rows if row.look]
    for row in rows:
        if needs_look and not row.look:
            continue
        print('%s\t%d KB\t%s\t%s\t%s' % ('?' if row.since is None else '%dd' % ((now - row.since) // 86400),
                                         kilobytes(row.size), row.name, row.state, row.reason))
    size = sum(row.size for row in look)
    tail = '; %d need a look (%d KB, %s of work that could not be saved as a patch)' % (len(look), kilobytes(size), gigabytes(size)) if look else ''
    print('kit-retained: %d retained, %d KB in %s%s' % (len(kept), sum(kilobytes(row.size) for row in kept),
                                                        os.path.join(kit_home, 'retained'), tail))
    return 0


def write_status(kit_home, count, size):
    """cache/kept-copies.status: `<count> <KB> <epoch>`, written as a whole or not at all."""
    cache = os.path.join(kit_home, 'cache')
    os.makedirs(cache, exist_ok=True)
    fd = os.open(cache, NOFOLLOW_DIR)
    try:
        write_new(fd, STATUS, ('%d %d %d\n' % (count, kilobytes(size), time.time())).encode())
    finally:
        os.close(fd)


def refresh_status(kit_home):
    _, look, size = summary(kit_home)
    write_status(kit_home, look, size)
    return 0


def mark_unsaved(root_fd, name, why):
    """Rewrite a kept copy's note (a new file, renamed into place): its class hint becomes unsaved and the
    reason settle gave is on it. From then on the policy answers needs_look. False when there is no copy
    or no readable note to rewrite."""
    state, text = read_plain(root_fd, name + '.why', retained.NOTE_LIMIT)
    if state != 'ok' or kind(root_fd, name) != stat.S_IFDIR:
        return False
    said, lines = 'not deleted by kit-tidy: %s' % one_line(why), []
    for line in text.decode('utf-8', 'replace').splitlines():
        if line.startswith('keep='):
            continue
        if line.startswith('why=') and said:
            lines += ['keep=unsaved', '%s; %s' % (line, said)]
            said = ''
        else:
            lines.append(line)
    if said:
        lines += ['keep=unsaved', 'why=' + said]
    try:
        write_new(root_fd, name + '.why', ('\n'.join(lines) + '\n').encode(), 0o600)
    except OSError:
        return False
    return True


# --- records taken aside ------------------------------------------------------------------------------------
# A record is deleted in three steps: out of runs into the private folder (one rename, with a note of what it
# is written first), a second look at every protective fact on the folder that came along, and only then the
# deletion, by descriptor. Nothing can reach it by its old name after the first step, so what was looked at
# is what is deleted. A tidy that dies leaves the folder with its note: the next one puts a whole record
# back, and finishes one whose deletion had begun (a .deleting mark, written before the first file goes).

def aside_path(kit_home):
    return os.path.join(kit_home, 'cache', ASIDE)


def open_aside(kit_home, create):
    """The private folder, as a descriptor; None when it is not there and is not to be made. A link in its
    place, or a folder that is not this user's, is refused."""
    cache = os.path.join(kit_home, 'cache')
    if create:
        os.makedirs(cache, exist_ok=True)
    try:
        cache_fd = os.open(cache, NOFOLLOW_DIR)
    except FileNotFoundError:
        return None
    try:
        if create:
            try:
                os.mkdir(ASIDE, 0o700, dir_fd=cache_fd)
            except FileExistsError:
                pass
        try:
            fd = os.open(ASIDE, NOFOLLOW_DIR, dir_fd=cache_fd)
        except FileNotFoundError:
            return None
    finally:
        os.close(cache_fd)
    if os.fstat(fd).st_uid != os.geteuid():
        os.close(fd)
        raise OSError('%s is not this user\'s folder' % aside_path(kit_home))
    return fd


def close_aside(kit_home, aside_fd):
    """Let go of the private folder, and take it away when nothing is left in it."""
    os.close(aside_fd)
    try:
        os.rmdir(aside_path(kit_home))
    except OSError:
        pass


def before_take_record(name):
    """Nothing. The moment between the look at a record and taking it aside, named so a test can act in it."""


def take_record(runs_fd, aside_fd, name, run_fd, where):
    """Move the record NAME out of runs into the private folder and return the name it has there. What came
    along must be the folder RUN_FD is open on, the one that was looked at; anything else is moved back."""
    seen = os.fstat(run_fd)
    entry = '%s.%d.%s' % (name[:120], os.getpid(), secrets.token_hex(4))
    note = {'v': 1, 'name': name, 'dev': seen.st_dev, 'ino': seen.st_ino, 'at': int(time.time()), 'from': where,
            'why': 'kit-tidy took this run record out of runs to delete it (the run ended more than 30 days ago)'}
    write_new(aside_fd, entry + '.json', (json.dumps(note, sort_keys=True) + '\n').encode(), 0o600, sync=True)
    try:
        os.rename(name, entry, src_dir_fd=runs_fd, dst_dir_fd=aside_fd)
    except OSError:
        forget(aside_fd, entry + '.json')
        raise
    try:
        got = os.lstat(entry, dir_fd=aside_fd)
    except OSError:
        got = None
    if got is None or not stat.S_ISDIR(got.st_mode) or (got.st_dev, got.st_ino) != (seen.st_dev, seen.st_ino):
        back = put_record_back(runs_fd, aside_fd, entry, name)
        raise OSError('it was replaced by something else while it was being deleted; what was there is %s'
                      % ('back in runs' if back else 'in %s' % os.path.join(os.path.dirname(where), 'cache', ASIDE, entry)))
    return entry


def put_record_back(runs_fd, aside_fd, entry, name):
    """Move a record back into runs under its old name. False when that name is taken or the move fails:
    it then stays where it is, with its note."""
    try:
        if kind(runs_fd, name) is not None:
            return False
        os.rename(entry, name, src_dir_fd=aside_fd, dst_dir_fd=runs_fd)
    except OSError:
        return False
    forget(aside_fd, entry + '.json')
    return True


def aside_name(aside_fd, entry):
    """The old name of the record ENTRY in the private folder, when its note is whole and names this very
    folder (device and inode); else None: nothing is known about it."""
    state, text = read_plain(aside_fd, entry + '.json', 1 << 16)
    if state != 'ok':
        return None
    try:
        value = json.loads(text.decode('utf-8'))
        st = os.lstat(entry, dir_fd=aside_fd)
    except (ValueError, OSError):
        return None
    name = value.get('name') if isinstance(value, dict) else None
    if not isinstance(name, str) or name in ('', '.', '..') or '/' in name or '\0' in name:
        return None
    if not stat.S_ISDIR(st.st_mode) or (value.get('dev'), value.get('ino')) != (st.st_dev, st.st_ino):
        return None
    return name


# --- the tidy ------------------------------------------------------------------------------------------------------

class Tidy:
    def __init__(self, kit_home, dry_run):
        self.kit_home, self.dry_run = kit_home, dry_run
        self.now = int(time.time())
        self.lines = []
        self.failed = 0
        self.errored = []           # (path, bytes) of copies kit-settle answered `error` for in this run
        self.counts = {'workspaces': 0, 'bytes': 0, 'records': 0}
        self.runs_fd = open_runs(kit_home)
        self.merged = Merged(dry_run)
        self.quarantined = []
        self.kept_known = True      # False: what is kept cannot be read, so no record may be taken for unneeded

    def say(self, text):
        self.lines.append(text)

    def would(self, past, present):
        return present if self.dry_run else past

    # quarantine

    def recover(self):
        """What a settle that was killed left in quarantine is put back, whole; nothing is finished or deleted
        (a dry run only looks)."""
        self.quarantined, kept_read, all_read = quarantine(self.kit_home, not self.dry_run)
        if not kept_read:
            self.kept_known = False
            self.say('the quarantine next to the kept copies could not be read; no record is deleted in this run')
        elif not all_read:
            self.say('the quarantine of a run folder could not be read; that run is left as it is')

    # kept workspaces

    def workspaces(self):
        try:
            root_fd, root = retained.open_root(self.kit_home, False, lock=False)
        except FileNotFoundError:
            return
        except OSError as error:
            self.kept_known = False
            self.say('the retained folder could not be opened (%s); no record is deleted in this run' % one_line(error.strerror or error))
            return
        try:
            for name, _, target, action, _ in kept_copies(self.kit_home, root_fd, self.runs_fd, self.now):
                if action != policy.SETTLE:
                    continue
                size = retained.disk_usage(root_fd, name)
                if self.dry_run:
                    self.counts['workspaces'] += 1
                    self.counts['bytes'] += size
                    self.say('would settle %s, %s (deleted only if its work proves to be in the patch)' % (name, retained.megabytes(size)))
                else:
                    self.settle(root_fd, root, name, target, size)
            self.orphan_notes(root_fd)
        finally:
            os.close(root_fd)

    def orphan_notes(self, root_fd):
        """Remove a .why note whose copy is gone: after a person settles a kept copy by hand its note stays, and
        a note keeps its run's record from ever expiring. Only when no folder of that name is in retained,
        kit-settle lists nothing in quarantine for that name (a settle in progress has taken the folder aside
        for a while), and the note is more than 24 hours old. Not when quarantine could not be read."""
        if not self.kept_known or any(entry.was == '-' for entry in self.quarantined):
            return
        aside = set(os.path.basename(entry.was) for entry in self.quarantined)
        try:
            entries = sorted(os.listdir(root_fd))
        except OSError:
            return
        for entry in entries:
            name = entry[:-4]
            if entry.startswith('.') or not entry.endswith('.why') or not name or name in aside:
                continue
            if kind(root_fd, name) is not None:
                continue
            try:
                modified = os.lstat(entry, dir_fd=root_fd).st_mtime
            except OSError:
                continue
            if self.now - modified <= policy.DAY:
                continue
            if self.dry_run:
                self.say('would remove the note %s (its copy is gone)' % entry)
            else:
                forget(root_fd, entry)
                self.say('removed the note %s (its copy is gone)' % entry)

    def settle(self, root_fd, root, name, target, size):
        """Run kit-settle on one kept copy and act on its one line. Only `deleted` means the copy is gone."""
        state, why = read_answer(*kit_settle(self.kit_home, target.record, os.path.join(root, name), target.repo, target.base))
        if state == 'deleted' and kind(root_fd, name) is not None:
            state, why = 'error', 'kit-settle said it was deleted, but it is still there'
        if state == 'deleted':
            forget(root_fd, name + '.why')
            self.counts['workspaces'] += 1
            self.counts['bytes'] += size
            self.say('deleted workspace %s, %s: its work is in %s' % (name, retained.megabytes(size), os.path.join(target.record, 'build.patch')))
        elif state == 'unsaved':
            noted = mark_unsaved(root_fd, name, why)
            self.say('kept workspace %s, it needs a look: %s%s' % (name, why, '' if noted else ' (its note could not be rewritten)'))
        elif state == 'busy':
            self.say('workspace %s is in use, tried again at the next tidy: %s' % (name, why))
        else:
            self.failed += 1
            self.errored.append((os.path.join(root, name), size))
            self.say('could not settle workspace %s: %s' % (name, why))

    # run records

    def kept_runs(self):
        """(runs, names): the runs a kept copy belongs to by its note's from=, and the names of everything
        kept (a copy named <run> or <run>-N is that run's). A note counts with or without its folder (a
        copy in quarantine has left its note behind), and so does what kit-settle listed in quarantine.
        None when that cannot be read: then every record is taken to have a kept copy."""
        if not self.kept_known:
            return None
        runs, names = set(), set()
        try:
            root_fd, root = retained.open_root(self.kit_home, False, lock=False)
        except FileNotFoundError:
            root_fd, root = None, os.path.join(self.kit_home, 'retained')
        except OSError:
            return None
        if root_fd is not None:
            try:
                for entry in os.listdir(root_fd):
                    if not entry.startswith('.'):
                        names.add(entry[:-4] if entry.endswith('.why') else entry)
                for name in names:
                    run = retained.run_name_of(self.kit_home, retained.read_note(root_fd, name))
                    if run:
                        runs.add(run)
            except OSError:
                return None
            finally:
                os.close(root_fd)
        for entry in self.quarantined:
            if os.path.dirname(entry.was) in (root, os.path.realpath(root)):
                names.add(os.path.basename(entry.was))
            for run in (retained.run_name_of(self.kit_home, {'from': entry.was}),
                        retained.run_name_of(self.kit_home, {'from': os.path.join(entry.record, 'wt')})):
                if run:
                    runs.add(run)
        return runs, names

    def record_facts(self, name, run_fd, kept):
        """(facts, manifest) of one run record; None when it cannot even be listed."""
        try:
            entries = os.listdir(run_fd)
        except OSError:
            return None
        known, manifest = manifest_of(run_fd)
        branch = recorded_branch(manifest, name)
        # A manifest that is there must say a value the builders write for a run that is over (or one that
        # holds it): any other value, type or no value is not known, and an unknown keeps the record. A run
        # with no manifest at all (a direct build) is aged by its files.
        cleanup = text_field(manifest, 'cleanup')
        unknown = known == 'unknown' or (known == 'ok' and cleanup not in policy.HELD_CLEANUP + policy.FINISHED_CLEANUP)
        named = kept is None or name in kept[0] or any(
            n == name or re.fullmatch(re.escape(name) + r'-[0-9]+', n) for n in kept[1])
        return RecordFacts(age=age_of(run_fd, entries, manifest, self.now),
                           has_wt='wt' in entries,
                           settling=settling(run_fd, entries),
                           kept_copy=named,
                           owner_alive=owner(run_fd) in ('alive', 'unknown'),
                           held=cleanup in policy.HELD_CLEANUP,
                           manifest_unknown=unknown,
                           has_leftovers=bool(droppable_leftovers(entries)),
                           has_branch=branch is not None and branch_state(*branch)[0] == 'ours'), manifest

    def records(self):
        if self.runs_fd is None:
            return
        self.recover_records()
        kept = self.kept_runs()
        try:
            names = sorted(os.listdir(self.runs_fd))
        except OSError:
            return
        for name in names:
            run_fd = open_run(self.runs_fd, name)
            if run_fd is None:
                continue
            try:
                self.record(name, run_fd, kept)
            finally:
                os.close(run_fd)

    def record(self, name, run_fd, kept):
        found = self.record_facts(name, run_fd, kept)
        if found is None:
            return
        facts, manifest = found
        if policy.asks_merged_record(facts):
            facts = dataclasses.replace(facts, merged=self.merged(name, run_fd, text_field(manifest, 'repo')))
            if facts.merged is None:
                self.say('would ask git whether the patch of %s is merged (its leftovers and its branch are dropped if it is)' % name)
        action, _ = policy.decide_record(facts)
        branch = recorded_branch(manifest, name)
        if action == policy.DELETE:
            if self.delete_record(name, run_fd):   # the branch only after the record is really gone
                self.drop_branch(branch)
        elif action == policy.DROP_EXTRAS:
            self.drop_leftovers(name, run_fd)
            self.drop_branch(branch)

    def drop_leftovers(self, name, run_fd):
        """Remove what a merged patch frees: every place's saved files and listing. A commits bundle stays
        (droppable_leftovers never names one); it goes with the record."""
        try:
            have = droppable_leftovers(os.listdir(run_fd))
            if not have:
                return
            if self.dry_run:
                self.say('would drop leftovers of %s (its patch is merged)' % name)
                return
            for entry in have:
                if kind(run_fd, entry) == stat.S_IFDIR:
                    retained.delete_tree(run_fd, entry, True)
                else:
                    os.unlink(entry, dir_fd=run_fd)
        except OSError as error:
            self.say('could not drop the leftovers of %s: %s' % (name, error))
            self.failed += 1
            return
        self.say('dropped leftovers of %s (its patch is merged)' % name)

    def drop_branch(self, branch):
        if branch is None:
            return
        repo, ref, commit = branch
        short = ref[len('refs/heads/'):]
        if self.dry_run:
            if branch_state(repo, ref, commit)[0] == 'ours':
                self.say('would drop branch %s in %s' % (short, repo))
            return
        state, why = drop_branch(repo, ref, commit)
        if state == 'dropped':
            self.say('dropped branch %s in %s' % (short, repo))
        elif state == 'left':
            self.say('left branch %s in %s: %s' % (short, repo, why))

    def delete_record(self, name, run_fd):
        """Delete a record whose facts said delete: taken aside, looked at again there, deleted. True when
        it is gone (in a dry run: when it would be tried)."""
        if self.dry_run:
            self.counts['records'] += 1
            self.say('would delete record %s' % name)
            return True
        before_take_record(name)
        try:
            aside_fd = open_aside(self.kit_home, True)
            if aside_fd is None:
                raise OSError('%s could not be made' % aside_path(self.kit_home))
        except OSError as error:
            return self.record_stays(name, error)
        try:
            try:
                entry = take_record(self.runs_fd, aside_fd, name, run_fd, os.path.join(self.kit_home, 'runs'))
            except OSError as error:
                return self.record_stays(name, error)
            where = os.path.join(aside_path(self.kit_home), entry)
            found = self.record_facts(name, run_fd, self.kept_runs())
            action, reason = policy.decide_record(found[0]) if found else (policy.KEEP, 'it cannot be read')
            if action != policy.DELETE:
                if put_record_back(self.runs_fd, aside_fd, entry, name):
                    self.say('record %s changed while it was being deleted (%s); it is back as it was' % (name, reason))
                    return False
                return self.record_stays(name, 'it changed while it was being deleted (%s) and its name is taken; it is in %s' % (reason, where))
            try:
                write_new(aside_fd, entry + '.deleting', b'', 0o600, sync=True)
                retained.delete_tree(aside_fd, entry)
            except OSError as error:
                return self.record_stays(name, '%s; what is left is in %s, and the next tidy finishes it' % (one_line(error.strerror or error), where))
            forget(aside_fd, entry + '.json', entry + '.deleting')
        finally:
            close_aside(self.kit_home, aside_fd)
        self.counts['records'] += 1
        self.say('deleted record %s' % name)
        return True

    def record_stays(self, name, why):
        self.failed += 1
        self.say('could not delete record %s: %s' % (name, one_line(getattr(why, 'strerror', None) or why)))
        return False

    def recover_records(self):
        """Records a tidy that was cut short left in the private folder: a whole one is put back into runs
        (this run then looks at it like any other), one whose deletion had begun is deleted the rest of the
        way, and anything without a usable note is said and left. A dry run only says."""
        try:
            aside_fd = open_aside(self.kit_home, False)
        except OSError as error:
            self.say('%s could not be read: %s' % (aside_path(self.kit_home), one_line(error.strerror or error)))
            return
        if aside_fd is None:
            return
        try:
            for entry in sorted(os.listdir(aside_fd)):
                if kind(aside_fd, entry) == stat.S_IFREG:
                    continue   # a note; it goes below when its folder is gone
                where = os.path.join(aside_path(self.kit_home), entry)
                name = aside_name(aside_fd, entry)
                if name is None:
                    self.say('%s has no usable note of which record it is: it needs a look' % where)
                elif kind(aside_fd, entry + '.deleting') is not None:
                    self.finish_record(aside_fd, entry, name, where)
                elif self.dry_run:
                    self.say('would put record %s back into runs (a tidy was cut short while deleting it)' % name)
                elif put_record_back(self.runs_fd, aside_fd, entry, name):
                    self.say('put record %s back into runs (a tidy was cut short while deleting it)' % name)
                else:
                    self.say('record %s is in %s and its old name is taken: it needs a look' % (name, where))
            if not self.dry_run:
                for note in os.listdir(aside_fd):
                    stem = note[:-5] if note.endswith('.json') else note[:-9] if note.endswith('.deleting') else None
                    if kind(aside_fd, note) == stat.S_IFREG and (stem is None or kind(aside_fd, stem) is None):
                        forget(aside_fd, note)
        except OSError as error:
            self.say('%s could not be read: %s' % (aside_path(self.kit_home), one_line(error.strerror or error)))
        finally:
            if self.dry_run:
                os.close(aside_fd)
            else:
                close_aside(self.kit_home, aside_fd)

    def finish_record(self, aside_fd, entry, name, where):
        if self.dry_run:
            self.say('would finish deleting record %s (a tidy was cut short)' % name)
            return
        try:
            retained.delete_tree(aside_fd, entry)
        except OSError as error:
            self.record_stays(name, '%s; what is left is in %s' % (one_line(error.strerror or error), where))
            return
        forget(aside_fd, entry + '.json', entry + '.deleting')
        self.counts['records'] += 1
        self.say('deleted record %s (a tidy that was cut short had begun)' % name)

    # the end

    def finish(self):
        """The summary line, from what is there now, and (after a real run) the status file."""
        rows = survey(self.kit_home, quarantined=self.quarantined if self.dry_run else None)
        look = [row for row in rows if row.look]
        size = sum(row.size for row in look)
        # A copy kit-settle answered `error` for is tried again next time, so no note or class says it needs
        # a look; for this run it does. One that is no longer where it was is in quarantine, and is counted there.
        listed = set(row.path for row in look)
        extra = [used for path, used in self.errored if path not in listed and os.path.lexists(path)]
        size += sum(extra)
        count = len(look) + len(extra)
        if self.dry_run:
            for row in look:
                self.say('needs a look: %s, %s: %s' % (row.path, retained.megabytes(row.size), row.reason))
        c = self.counts
        self.say('kit-tidy: %s %d workspaces (%s), %s%d records; %d workspaces need a look (%s)' % (
            self.would('deleted', 'would settle'), c['workspaces'], retained.megabytes(c['bytes']),
            self.would('', 'would delete '), c['records'], count, gigabytes(size)))
        if not self.dry_run:
            try:
                write_status(self.kit_home, count, size)
            except OSError as error:
                self.say('could not write the status file: %s' % error)
        if self.runs_fd is not None:
            os.close(self.runs_fd)


def run(kit_home, dry_run):
    tidy = Tidy(kit_home, dry_run)
    try:
        tidy.recover()
        tidy.workspaces()
        tidy.records()
    finally:
        tidy.finish()
    for line in tidy.lines:
        print(line)
    return 4 if tidy.failed else 0


def main(argv):
    if len(argv) >= 3 and argv[1] == 'run':
        found = retained.options(argv[3:], (), ('--dry-run',))
        if found is not None:
            return run(argv[2], '--dry-run' in found)
    if len(argv) >= 3 and argv[1] == 'list':
        found = retained.options(argv[3:], ('--repo',), ('--needs-look',))
        if found is not None:
            return list_copies(argv[2], found.get('--repo'), '--needs-look' in found)
    if len(argv) == 3 and argv[1] == 'status':
        return refresh_status(argv[2])
    return 2


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv))
    except OSError as error:
        print('kit-tidy: %s' % error, file=sys.stderr)
        sys.exit(4)
