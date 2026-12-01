#!/usr/bin/env python3
"""Which files of a build's copy matter. The one place that knows.

A build runs in a copy of the repo. Its patch is made by staging that copy against the base commit.
Installed dependencies and caches (node_modules, __pycache__, .venv ...) are not the build's work: git
ignores them, nothing wants them in a patch, and they can hold hard-linked files that staging must
refuse. They are "regenerable": made again by the next install. This module owns the list of such names
and the questions asked about them.

What the repo's own files are is read from the base commit, by git: REPO (anything `git -C` takes: the
source repo, a clone of it, a saved git directory) and REV. Never from a list kept in the run folder,
which an agent can write: a name added there used to hide a file from the patch check and from the
leftovers (review 2, finding 9).

  workspace_files.py regen-dirs COPY REPO REV
      Prints, NUL separated and relative to the copy, every folder that has a regenerable name and in
      which REV names nothing: folders the build made, not the repo's. It does not descend into one.
      Staging treats these as not there (never scanned, copied, staged or counted).
  workspace_files.py size COPY SKIPPED_FILE
      Prints the allocated size of the copy in KB (like `du -sk`), in one pass: links are not followed,
      the folders listed (NUL separated) in SKIPPED_FILE are not entered or counted, and a file with
      several names counts once per (device, inode). The growth cap in the preflight uses it, so a big
      file hard-linked between two skipped folders cannot be taken off twice.
  workspace_files.py staged-inside SKIPPED_FILE
      Reads NUL-separated staged paths on stdin and prints those that lie inside a folder listed (NUL
      separated) in SKIPPED_FILE; exit 1 when there are any. Compared after Unicode normalisation (NFC)
      and ignoring case, because the volume may do both: git and this module must not be able to
      disagree about which folder is meant. Staging runs it on the index before the patch is written.
  workspace_files.py save-leftovers RECORD COPY REPO REV
      The leftover files of the copy are those that neither REV nor RECORD/build.patch names,
      regenerable ones apart (an ignored log, say). Saves them into the record, all of them or none
      (review 3, finding 5): regular files with one hard link, and symbolic links (copied as links, never
      followed), 100 MB in all at most. When they do not all fit, or one of them cannot be saved (a file
      with several hard links, a special file, a file or folder that cannot be read), nothing is saved
      and the reason is `N leftover files could not be saved (SIZE; first: PATH): WHY` (exit 3): the
      copy must then stay, and a person decides.
      Where they go: each copy of a run has a place of its own in the record (review 3, finding 6), the
      first `leftovers`, the next `leftovers-2`, and so on. A place is up to three names side by side:
          leftovers/                  the files, under their paths in the copy (only when there are any)
          leftovers-commits.bundle    a git bundle of the commits the copy's own .git held (only settle
                                      asks for one, lib/settle.py; it counts toward the 100 MB)
          leftovers.txt               the listing, written last: a place is a finished save only with it.
                                      Line 1 `N files saved (B bytes), 0 skipped`; line 2 `copy`, where
                                      the copy was, and what tells it from every other folder (device,
                                      inode, time of creation); then `saved`, size and path per file, and
                                      `commits`, size, the bundle's name and how many commits for a bundle.
      A copy that is saved again (a settle that was cut short after its save) takes its own place again;
      a place that holds another copy's save, or anything this did not write whole, is never written to,
      replaced or removed. Saves into one record run one at a time (a lock on the record folder).
      The save is built in a private folder and put in place only when complete: a listing alone proves
      nothing (review 2, finding 7), and a file that changes while it is copied makes the save fail (exit
      2). Nothing to save writes nothing. Exit 0 when the save finished: the copy may only be deleted
      after exit 0. It prints `saved N files, 0 skipped` on stdout.
  workspace_files.py leftovers-count RECORD [COPY [SINCE]]
      Prints `saved N files, K skipped, C commits, in PLACE` as the newest finished save in RECORD lists
      them (PLACE: `leftovers`, `leftovers-2`, ...). With COPY: the newest save of the copy that was at
      that path; with SINCE (epoch seconds) too: only one finished at or after it. Exit 2 when there is none.

Names of regenerable folders are matched by exact case: a folder spelled Node_Modules is not
regenerable, so it is scanned in full (stricter), never skipped. A folder is only regenerable when REV
names nothing inside it, compared the way the volume may compare (NFC, case ignored): a doubt means the
folder is looked at in full.

Exit 2, with a message on stderr, when the base commit's files cannot be listed or a command is misused:
a caller that gets 2 from regen-dirs must skip nothing. Links are never followed, and a link named like a
regenerable folder is not a folder. Python 3.9, standard library only.
"""
import sys
sys.dont_write_bytecode = True   # before the kit's own modules are loaded: nothing is written beside them

import fcntl
import os
import re
import stat
import subprocess
import time
import unicodedata

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import retained
import tidy_policy

REGEN_DIRS = ('__pycache__', '.pytest_cache', '.mypy_cache', '.ruff_cache', '.tox', '.nox', '.hypothesis',
              '.venv', 'venv', 'node_modules', '.cache', '.next', '.nuxt', '.output', '.turbo',
              '.svelte-kit', '.parcel-cache', '.vite', '.gradle', '.eggs')
REGEN_DIR_SUFFIXES = ('.egg-info',)
REGEN_FILES = ('.DS_Store', '.coverage')
REGEN_FILE_SUFFIXES = ('.pyc', '.pyo')


class Unavailable(Exception):
    """The copy or its export list cannot be read: the caller must not skip or trust anything."""


class Unsavable(Exception):
    """Leftover files of a copy do not all fit the budget, or one of them cannot be saved. Nothing was
    saved: the copy must stay, and a person decides. The text is the one line a person reads."""

    def __init__(self, count, size, first, why):
        Exception.__init__(self, '%d leftover files could not be saved (%s; first: %s): %s' % (
            count, retained.megabytes(size), ' '.join(first.split()) or first, why))


def is_regen_dir(name):
    return name in REGEN_DIRS or name.endswith(REGEN_DIR_SUFFIXES)


def is_regen_file(name):
    return name in REGEN_FILES or name.endswith(REGEN_FILE_SUFFIXES)


# Copied from settle.py: importing it here would cycle through its workspace_files import.
# Missing objects must stay unavailable, never fetched using a command from repo config.
NO_TRANSPORT = ['-c', 'protocol.allow=never'] + [arg for name in ('ext', 'fd', 'file', 'ftp', 'ftps', 'git', 'http', 'https', 'ssh')
                                                 for arg in ('-c', 'protocol.%s.allow=never' % name)]
READ_ONLY_GIT = {'GIT_NO_LAZY_FETCH': '1', 'GIT_NO_REPLACE_OBJECTS': '1', 'GIT_TERMINAL_PROMPT': '0'}


def git_command(args, env=None):
    """(argv, environment) for git with nothing from the host, as kit_git runs it: no system or global
    config, no hooks, no fsmonitor, no inherited environment."""
    safe = {'PATH': '/usr/bin:/bin', 'HOME': '/var/empty/kit-git-home-none', 'GIT_CONFIG_NOSYSTEM': '1',
            'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_OPTIONAL_LOCKS': '0'}
    safe.update(READ_ONLY_GIT)
    safe.update(env or {})
    return ['git', '-c', 'core.hooksPath=/dev/null', '-c', 'core.fsmonitor=false'] + NO_TRANSPORT + list(args), safe


def safe_git(args, env=None):
    """Run git_command and wait: the finished process, or None when git could not be run."""
    argv, safe = git_command(args, env)
    try:
        return subprocess.run(argv, cwd='/', env=safe, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL)
    except OSError:
        return None


def base_paths(repo, rev):
    """Every path the commit REV of REPO holds (files, links, submodule entries), as git lists them. This
    is what the copy held before any agent touched it. Raises Unavailable when git cannot say."""
    if not repo or not rev or rev.startswith('-'):
        raise Unavailable('no repo or base commit to list the exported files from')
    done = safe_git(['-C', repo, 'ls-tree', '-r', '-z', '--name-only', rev + '^{commit}'])
    if done is None or done.returncode != 0:
        raise Unavailable('the files of the base commit could not be listed (%s in %s)' % (rev, repo))
    return frozenset(os.fsdecode(p) for p in done.stdout.split(b'\0') if p)


def read_paths(path):
    """The NUL-separated paths in a file."""
    try:
        with open(path, 'rb') as f:
            return [os.fsdecode(p) for p in f.read().split(b'\0') if p]
    except OSError as error:
        raise Unavailable('no readable list (%s)' % path) from error


def _holding(paths):
    """Every folder that has one of PATHS inside it."""
    folders = set()
    for p in paths:
        bits = p.split('/')
        for n in range(1, len(bits)):
            folders.add('/'.join(bits[:n]))
    return folders


def _same(path):
    """A path in the one form both sides are compared in: NFC, case folded."""
    return unicodedata.normalize('NFC', unicodedata.normalize('NFC', path).casefold())


def _holding_same(paths):
    """_holding in the compared form: asked before a folder is called regenerable, so that a name the
    volume would take for a tracked folder's (other case, other normalisation) is never skipped."""
    return set(_same(folder) for folder in _holding(paths))


def regen_dirs(copy, exported):
    """The regenerable folders of the copy that EXPORTED (base_paths) names nothing in, sorted, relative."""
    holding = _holding_same(exported)
    if os.path.islink(copy) or not os.path.isdir(copy):
        raise Unavailable('the copy is not a folder (%s)' % copy)
    found = []
    for top, dirs, _files in os.walk(copy):
        here = os.path.relpath(top, copy)
        keep = []
        for d in sorted(dirs):
            rel = d if here == '.' else here + '/' + d
            if top == copy and d == '.git':
                continue  # the copy's own git directory is never entered
            if os.path.islink(os.path.join(top, d)):
                continue  # a link is not a folder, and os.walk must not follow it
            if is_regen_dir(d) and _same(rel) not in holding:
                found.append(rel)
            else:
                keep.append(d)
        dirs[:] = keep
    return sorted(found)


def size_kb(copy, skipped):
    """Allocated KB of the copy without the SKIPPED folders, each (device, inode) once, links not followed."""
    skipped = set(skipped)
    seen, blocks = set(), 0

    def count(path):
        nonlocal blocks
        st = os.lstat(path)
        if (st.st_dev, st.st_ino) not in seen:
            seen.add((st.st_dev, st.st_ino))
            blocks += st.st_blocks

    def unreadable(error):
        raise Unavailable('could not read %s' % getattr(error, 'filename', copy))

    if os.path.islink(copy) or not os.path.isdir(copy):
        raise Unavailable('the copy is not a folder (%s)' % copy)
    try:
        count(copy)
        for top, dirs, files in os.walk(copy, onerror=unreadable):
            here = os.path.relpath(top, copy)
            keep = []
            for d in dirs:
                rel = d if here == '.' else here + '/' + d
                if rel in skipped and not os.path.islink(os.path.join(top, d)):
                    continue
                count(os.path.join(top, d))
                keep.append(d)
            dirs[:] = keep
            for name in files:
                count(os.path.join(top, name))
    except OSError as error:
        raise Unavailable('could not measure the copy (%s)' % error) from error
    return (blocks * 512 + 1023) // 1024


def staged_inside(skipped_file, staged):
    """Those of the staged paths (bytes, split on NUL by the caller) that lie inside a skipped folder."""
    folders = [_same(p) for p in read_paths(skipped_file)]
    hits = []
    for raw in staged:
        path = _same(os.fsdecode(raw))
        if any(path == d or path.startswith(d + '/') for d in folders):
            hits.append(os.fsdecode(raw))
    return hits


def _named(fields):
    """The paths `git apply --numstat -z` names, from its NUL-split output."""
    named, i = set(), 0
    while i < len(fields):
        parts = fields[i].split(b'\t', 2)
        if len(parts) == 3 and parts[2] == b'':
            named.update(os.fsdecode(f) for f in fields[i + 1:i + 3])
            i += 3
        else:
            if len(parts) == 3:
                named.add(os.fsdecode(parts[2]))
            i += 1
    return named


def _leftover_entries(copy, exported, named):
    """The files of the copy that the patch cannot hold, as relative paths: neither in the base commit
    nor named by the patch, regenerable ones apart. A folder that cannot be read raises Unsavable: what
    is in it cannot be told, and a save that left it out would not be a save."""
    holding = _holding_same(exported | named)
    found = []

    def unreadable(error):
        where = getattr(error, 'filename', None) or copy
        raise Unsavable(1, 0, os.path.relpath(where, copy), 'the folder cannot be read, so what is in it cannot be told')

    for top, dirs, files in os.walk(copy, onerror=unreadable):
        if top == copy and '.git' in dirs:
            dirs.remove('.git')
        here = os.path.relpath(top, copy)
        # Inside a folder that is regenerable (one we only entered because it holds a tracked path): what
        # is neither exported nor named is regenerable too.
        inside = here != '.' and any(is_regen_dir(part) for part in here.split(os.sep))
        walk = []
        for d in dirs:
            rel = d if here == '.' else here + '/' + d
            if os.path.islink(os.path.join(top, d)):
                walk.append(d)  # a link is not walked (os.walk does not follow it) but it is an entry below
            elif is_regen_dir(d) and _same(rel) not in holding:
                continue  # nothing tracked inside: not walked at all
            else:
                walk.append(d)
        dirs[:] = walk
        for name in files + [d for d in dirs if os.path.islink(os.path.join(top, d))]:
            rel = os.path.relpath(os.path.join(top, name), copy)
            if rel in exported or rel in named or inside:
                continue
            if is_regen_file(name) and not os.path.islink(os.path.join(top, name)):
                continue
            found.append(rel)
    return found


# --- leftovers ------------------------------------------------------------------------------------------

NOFOLLOW_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
LEFTOVERS, LISTING_SUFFIX, BUNDLE_SUFFIX = 'leftovers', '.txt', '-commits.bundle'
BUILDING = '.leftovers.new.'       # a save being made: a folder, and a bundle beside it
PLACES = 10000                     # leftovers, leftovers-2 ... : more than a run ever has copies
PLACE_NAME = re.compile(r'leftovers(-(?:[2-9]|[1-9][0-9]+))?(\.txt|-commits\.bundle)?')
LOCK_WAIT = 120                    # seconds a save waits for another save into the same record


def _patch_names(record):
    """The paths build.patch names, asked of git with nothing from the host (safe_git)."""
    patch = os.path.join(record, 'build.patch')
    if os.path.islink(patch) or not os.path.isfile(patch):
        raise Unavailable('no build.patch saved')
    if os.path.getsize(patch) == 0:
        return set()
    done = safe_git(['apply', '--numstat', '-z', patch])
    if done is None or done.returncode != 0:
        raise Unavailable('could not read build.patch')
    return _named(done.stdout.split(b'\0'))


def _open_parent(copy_fd, rel):
    """(descriptor of the folder holding REL, its last name), every folder opened without following a link.
    The caller closes the descriptor."""
    parts = rel.split('/')
    if not all(parts) or '..' in parts or '.' in parts:
        raise OSError('odd path')
    fd = os.dup(copy_fd)
    try:
        for part in parts[:-1]:
            nxt = os.open(part, NOFOLLOW_DIR, dir_fd=fd)
            os.close(fd)
            fd = nxt
    except OSError:
        os.close(fd)
        raise
    return fd, parts[-1]


def _classify(copy_fd, rel):
    """(kind, size, reason): kind is 'file' or 'link', or None for an entry that cannot be saved, with the
    reason."""
    try:
        parent, name = _open_parent(copy_fd, rel)
        try:
            st = os.lstat(name, dir_fd=parent)
        finally:
            os.close(parent)
    except OSError:
        return None, 0, 'it cannot be read'
    if stat.S_ISLNK(st.st_mode):
        return 'link', st.st_size, ''
    if not stat.S_ISREG(st.st_mode):
        return None, 0, 'it is not a regular file or link'
    if st.st_nlink != 1:
        return None, st.st_size, 'it has more than one hard link'
    return 'file', st.st_size, ''


def _make_dirs(root_fd, rel):
    """Make the folders of REL (not its last name) below ROOT_FD; return the last folder's descriptor."""
    fd = os.dup(root_fd)
    try:
        for part in rel.split('/')[:-1]:
            try:
                os.mkdir(part, 0o700, dir_fd=fd)
            except FileExistsError:
                pass
            nxt = os.open(part, NOFOLLOW_DIR, dir_fd=fd)
            os.close(fd)
            fd = nxt
    except OSError:
        os.close(fd)
        raise
    return fd


def _copy_one(copy_fd, root_fd, rel, kind, size):
    """Copy one file or link of the copy into the folder being built. The whole file as it was when it was
    listed, or nothing: a file that cannot be read is Unsavable, and one that is not that file any more
    (other kind, other size, written to while it was read) is Unavailable. Neither is saved in part."""
    changed = Unavailable('%s changed while it was being saved' % rel)
    unreadable = Unsavable(1, size, rel, 'it cannot be read')
    try:
        src_parent, name = _open_parent(copy_fd, rel)
    except OSError as error:
        raise unreadable from error
    try:
        dst_parent = _make_dirs(root_fd, rel)
        try:
            if kind == 'link':
                try:
                    target = os.readlink(name, dir_fd=src_parent)
                except OSError as error:
                    raise changed from error
                if len(os.fsencode(target)) != size:
                    raise changed
                os.symlink(target, name, dir_fd=dst_parent)
                return
            try:
                fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=src_parent)
            except OSError as error:
                raise unreadable from error
            with os.fdopen(fd, 'rb') as reader:
                first = os.fstat(reader.fileno())
                if not stat.S_ISREG(first.st_mode) or first.st_nlink != 1 or first.st_size != size:
                    raise changed
                out = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dst_parent)
                with os.fdopen(out, 'wb') as writer:
                    copied = 0
                    while copied <= size:   # one read past the listed size shows a file that grew
                        try:
                            data = reader.read(1 << 20)
                        except OSError as error:
                            raise unreadable from error
                        if not data:
                            break
                        writer.write(data)
                        copied += len(data)
                    last = os.fstat(reader.fileno())
                    if copied != size or (last.st_size, last.st_mtime_ns) != (first.st_size, first.st_mtime_ns):
                        raise changed
                    os.fchmod(writer.fileno(), stat.S_IMODE(first.st_mode))
        finally:
            os.close(dst_parent)
    finally:
        os.close(src_parent)


def _write_new(dir_fd, name, data):
    """Write the file NAME as a new file under a name of its own and rename it into place: never through
    a link, and never a half-written NAME."""
    tmp = '.%s.%d' % (name, os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dir_fd)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(data)
        os.rename(tmp, name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
    except OSError:
        try:
            os.unlink(tmp, dir_fd=dir_fd)
        except OSError:
            pass
        raise


def _lstat(name, dir_fd):
    try:
        return os.lstat(name, dir_fd=dir_fd)
    except FileNotFoundError:
        return None


def _remove(dir_fd, name):
    """Remove NAME in DIR_FD whatever it is: a folder with all in it, or the one entry. Links are not followed."""
    st = _lstat(name, dir_fd)
    if st is None:
        return
    if stat.S_ISDIR(st.st_mode):
        retained.delete_tree(dir_fd, name, True)
    else:
        os.unlink(name, dir_fd=dir_fd)


def _place(number):
    return LEFTOVERS if number == 1 else '%s-%d' % (LEFTOVERS, number)


def _identity(st):
    """What tells one copy's folder from every other folder there ever was: device, inode and the time it
    was made. '' on a system that does not keep that time: an inode number alone can come back for a new
    folder once the old one is deleted, so there no two saves are ever taken to be of the same copy."""
    born = getattr(st, 'st_birthtime', None)
    return '%d:%d:%d' % (st.st_dev, st.st_ino, int(born * 1e9)) if born else ''


def _read_listing(record_fd, place):
    """The listing of PLACE as (lines, modification time in seconds), or None when it is not there. One
    that is there and is not a plain file raises Unavailable."""
    try:
        fd = os.open(place + LISTING_SUFFIX, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=record_fd)
    except FileNotFoundError:
        return None
    except OSError as error:
        raise Unavailable('%s is not a plain file' % (place + LISTING_SUFFIX)) from error
    with os.fdopen(fd, 'rb') as listing:
        st = os.fstat(listing.fileno())
        if not stat.S_ISREG(st.st_mode):
            raise Unavailable('%s is not a plain file' % (place + LISTING_SUFFIX))
        return listing.read().decode('utf-8', 'surrogateescape').split('\n'), int(st.st_mtime)


def _copy_line(lines):
    """(where the copy was, its identity) from a listing's second line; ('', '') when it has none."""
    fields = lines[1].split('\t') if len(lines) > 1 else []
    return (fields[1], fields[2]) if len(fields) == 3 and fields[0] == 'copy' else ('', '')


def _places(record_fd):
    """{place number: the names it has in the record}, for every name in the record that is a place's.
    Anything under such a name that is not what a save writes there (a link, a file where the folder
    should be) raises Unavailable: nothing is written next to something that is not understood."""
    found = {}
    for name in os.listdir(record_fd):
        match = PLACE_NAME.fullmatch(name)
        if not match:
            continue
        st = _lstat(name, record_fd)
        if st is None:
            continue
        wanted = stat.S_ISREG if match.group(2) else stat.S_ISDIR
        if not wanted(st.st_mode):
            raise Unavailable('%s is not a %s' % (name, 'plain file' if match.group(2) else 'folder'))
        found.setdefault(int(match.group(1)[1:]) if match.group(1) else 1, set()).add(name)
    return found


def _choose_place(record_fd, identity):
    """(place, is its own earlier save there) for a copy with IDENTITY: the place that holds a finished
    save of this very copy, else the first place nothing is in. A place with anything in it that is not
    this copy's own finished save is passed over: another copy's save, and what a save that was cut short
    left (it may be all that is left of some copy's files)."""
    taken = _places(record_fd)
    if identity:
        for number in sorted(taken):
            listing = _read_listing(record_fd, _place(number))
            if listing is not None and _copy_line(listing[0])[1] == identity:
                return _place(number), True
    for number in range(1, PLACES):
        if number not in taken:
            return _place(number), False
    raise Unavailable('no free place for leftovers in the record')


def _copy_bundle(record_fd, source, name):
    """Copy the bundle file SOURCE into the record under the private name NAME; returns its size."""
    with open(source, 'rb') as reader:
        first = os.fstat(reader.fileno())
        if not stat.S_ISREG(first.st_mode):
            raise Unavailable('the bundle of commits is not a plain file')
        out = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=record_fd)
        with os.fdopen(out, 'wb') as writer:
            copied = 0
            for data in iter(lambda: reader.read(1 << 20), b''):
                writer.write(data)
                copied += len(data)
        if copied != first.st_size or os.fstat(reader.fileno()).st_mtime_ns != first.st_mtime_ns:
            raise Unavailable('the bundle of commits changed while it was being saved')
    return copied


def _build(copy_fd, record_fd, fresh, files):
    """Copy the leftover FILES [(path, kind, size)] into the new private folder FRESH of the record. All of
    them, or the folder is taken away again and the failure is raised."""
    os.mkdir(fresh, 0o700, dir_fd=record_fd)
    try:
        root_fd = os.open(fresh, NOFOLLOW_DIR, dir_fd=record_fd)
        try:
            for rel, kind, size in files:
                _copy_one(copy_fd, root_fd, rel, kind, size)
        finally:
            os.close(root_fd)
    except BaseException:
        try:
            _remove(record_fd, fresh)
        except OSError:
            pass
        raise


def _lock(record_fd, wait, waiting):
    """Hold the record folder for one save at a time (a kernel lock: it goes when this process does).
    WAITING, when given, is called while another save holds it, and may raise to give up."""
    deadline = time.time() + wait
    while True:
        try:
            fcntl.flock(record_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except OSError:
            if time.time() >= deadline:
                raise Unavailable('another save into this run folder is still running')
            if waiting is not None:
                waiting()
            time.sleep(0.1)


def _publish(record_fd, place, own, fresh, files, bundle, origin, identity):
    """Put a finished save in PLACE. The listing is written last: a place counts as a save only with it.
    OWN: the place holds this very copy's earlier save, which goes first (its listing before anything
    else). The copy it was made from is still there, so nothing is lost when this is cut short."""
    listing, folder, held = place + LISTING_SUFFIX, place, place + BUNDLE_SUFFIX
    if own:
        for name in (listing, folder, held):
            _remove(record_fd, name)
    if files:
        os.rename(fresh, folder, src_dir_fd=record_fd, dst_dir_fd=record_fd)
    lines = ['%d files saved (%d bytes), 0 skipped' % (len(files), sum(size for _rel, _kind, size in files)),
             'copy\t%s\t%s' % (' '.join(origin.split()), identity)]
    lines += ['saved\t%d\t%s' % (size, rel) for rel, _kind, size in files]
    if bundle:
        tmp, size, count = bundle
        os.rename(tmp, held, src_dir_fd=record_fd, dst_dir_fd=record_fd)
        lines.append('commits\t%d\t%s\t%s of the copy\'s own beyond the base commit (and whatever else its refs held), as a git bundle: '
                     'git fetch %s "refs/*:refs/copy/*"' % (size, held, '1 commit' if count == 1 else '%d commits' % count, held))
    _write_new(record_fd, listing, ('\n'.join(lines) + '\n').encode('utf-8', 'surrogateescape'))


def save_leftovers(record, copy, exported=None, cap=None, commits=None, origin=None, wait=LOCK_WAIT, waiting=None):
    """Save what the patch cannot hold of the copy into a place of its own in RECORD, made new from the copy
    as it is now: all of it, or nothing. EXPORTED is base_paths of the commit the copy was made from.
    COMMITS: (path of a git bundle, how many commits it holds) to be saved with the files, or None. ORIGIN:
    where the copy is known to be (the listing names it; default COPY). WAIT: seconds to wait for another
    save into the same record (WAITING: see _lock). Returns (files saved, 0). Raises
    Unsavable when the files and the bundle do not all fit, or one cannot be saved; Unavailable (or OSError)
    when the save could not be made. Either way no earlier save was touched."""
    if exported is None:
        raise Unavailable('the files of the base commit were not given, so the leftover files cannot be told')
    cap = tidy_policy.LEFTOVERS_CAP if cap is None else cap
    if os.path.islink(copy) or not os.path.isdir(copy):
        raise Unavailable('the copy is not a folder (%s)' % copy)
    entries = sorted(_leftover_entries(copy, frozenset(exported), _patch_names(record)))
    try:
        record_fd = os.open(record, NOFOLLOW_DIR)
    except OSError as error:
        raise Unavailable('cannot open the run folder: %s' % error.strerror) from error
    try:
        copy_fd = os.open(copy, NOFOLLOW_DIR)
        try:
            rows = [(rel, ) + _classify(copy_fd, rel) for rel in entries]
            bad = [row for row in rows if row[1] is None]
            if bad:
                raise Unsavable(len(bad), sum(row[2] for row in bad), bad[0][0], bad[0][3])
            files = [(rel, kind, size) for rel, kind, size, _why in rows]
            if not files and not commits:
                return 0, 0
            packed = os.stat(commits[0]).st_size if commits else 0
            total = sum(size for _rel, _kind, size in files) + packed
            if total > cap:   # before anything is written: a save is all or nothing
                biggest = max(files, key=lambda row: row[2])[0] if files else 'the bundle of commits'
                raise Unsavable(len(files), total, biggest, 'they do not fit in the %s that are saved for one copy%s' % (
                    '%d MB' % (cap // 10 ** 6) if cap >= 10 ** 6 else '%d bytes' % cap,
                    ' (%s of that are its commits)' % retained.megabytes(packed) if packed else ''))
            _lock(record_fd, wait, waiting)
            fresh = BUILDING + str(os.getpid())
            for name in os.listdir(record_fd):
                if name.startswith(BUILDING):
                    _remove(record_fd, name)   # what a save that was cut short was building; nothing else is touched
            identity = _identity(os.fstat(copy_fd))
            place, own = _choose_place(record_fd, identity)
            held = None
            try:
                if commits:
                    held = (fresh + '.bundle', _copy_bundle(record_fd, commits[0], fresh + '.bundle'), commits[1])
                    if held[1] != packed:
                        raise Unavailable('the bundle of commits changed while it was being saved')
                if files:
                    _build(copy_fd, record_fd, fresh, files)
                _publish(record_fd, place, own, fresh, files, held, origin or copy, identity)
            except BaseException:
                for name in (fresh, fresh + '.bundle'):
                    try:
                        _remove(record_fd, name)
                    except OSError:
                        pass
                raise
            return len(files), 0
        finally:
            os.close(copy_fd)
    finally:
        os.close(record_fd)


def leftovers_count(record, origin=None, since=None):
    """(saved, skipped, commits, place) as the newest finished save in RECORD lists them; with ORIGIN, the
    newest of the copy that was at that path, and with SINCE (epoch seconds) only one written at or after it.
    Raises Unavailable when there is none."""
    try:
        record_fd = os.open(record, NOFOLLOW_DIR)
    except OSError as error:
        raise Unavailable('no run folder at %s' % record) from error
    try:
        best = None
        for number in sorted(_places(record_fd)):
            listing = _read_listing(record_fd, _place(number))
            if listing is None:
                continue
            lines, written = listing
            if origin is not None and _copy_line(lines)[0] != ' '.join(origin.split()):
                continue
            if since is not None and written < since:
                continue
            if best is None or written >= best[0]:
                best = (written, lines, _place(number))
    finally:
        os.close(record_fd)
    if best is None:
        raise Unavailable('no finished save of leftovers in %s' % record)
    _written, lines, place = best
    commits = [line.split('\t') for line in lines if line.startswith('commits\t')]
    count = 0
    if commits and len(commits[0]) > 3 and commits[0][3].split(' ')[0].isdigit():
        count = int(commits[0][3].split(' ')[0])
    return (sum(1 for l in lines if l.startswith('saved\t')), sum(1 for l in lines if l.startswith('skipped\t')), count, place)


def _usage():
    print('usage: workspace_files.py regen-dirs COPY REPO REV | size COPY SKIPPED_FILE | staged-inside SKIPPED_FILE | '
          'save-leftovers RECORD COPY REPO REV | leftovers-count RECORD [COPY [SINCE]]', file=sys.stderr)
    return 2


def main(argv):
    command, args = (argv[0], argv[1:]) if argv else ('', [])
    try:
        if command == 'regen-dirs' and len(args) == 3:
            out = b''.join(os.fsencode(rel) + b'\0' for rel in regen_dirs(args[0], base_paths(args[1], args[2])))
            sys.stdout.buffer.write(out)
            sys.stdout.buffer.flush()
            return 0
        if command == 'size' and len(args) == 2:
            print(size_kb(args[0], read_paths(args[1])))
            return 0
        if command == 'staged-inside' and len(args) == 1:
            hits = staged_inside(args[0], [p for p in sys.stdin.buffer.read().split(b'\0') if p])
            for hit in hits:
                print(hit)
            return 1 if hits else 0
        if command == 'save-leftovers' and len(args) == 4:
            print('saved %d files, %d skipped' % save_leftovers(args[0], args[1], base_paths(args[2], args[3])))
            return 0
        if command == 'leftovers-count' and 1 <= len(args) <= 3 and (len(args) < 3 or re.fullmatch(r'[0-9]{1,12}', args[2])):
            print('saved %d files, %d skipped, %d commits, in %s' % leftovers_count(
                args[0], args[1] if len(args) > 1 else None, int(args[2]) if len(args) > 2 else None))
            return 0
    except Unsavable as error:
        print('workspace_files: %s' % error, file=sys.stderr)
        return 3
    except Unavailable as error:
        print('workspace_files: %s' % error, file=sys.stderr)
        return 2
    except OSError as error:
        print('workspace_files: %s' % error, file=sys.stderr)
        return 4
    return _usage()


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
