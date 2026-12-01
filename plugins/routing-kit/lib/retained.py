#!/usr/bin/env python3
"""Retained build copies: the mechanics of moving one in, reading its note, and the owner's own prune.

Everything here works through an open descriptor of the retained folder, never through its path
again: a folder or a copy that is swapped for something else while this runs is not followed.

This module decides nothing about WHEN a copy goes: that is lib/tidy_policy.py, applied by lib/tidy.py,
and the only thing that deletes a copy by itself is kit-settle (lib/settle.py), on proof that its work is
in the run's patch. A copy's note carries a class hint (keep=leftovers, agent-open or unsaved): it says
when to try and whom to warn, never that a copy may go.

What is here: moving a copy in (retain), reading a note, how much disk a folder uses, deleting a folder
through descriptors (delete_tree, which settle uses too), and prune: the one command that deletes a copy
because a person said so, whatever its class. Prune takes the copy aside exactly as settle does (the same
code: one rename into the quarantine folder .settling, a record of what was taken written first, the
folder that came along checked to be the one that was looked at), so a prune that is killed before it
deleted anything leaves a copy that `kit-settle --quarantined` lists and the next prune, tidy or settle
puts back. One that was cut short while deleting leaves what is listed there as partial: nothing puts that
back or deletes it by itself, and the next prune that reaches its age deletes the rest (prune_partial).

  retained.py retain KIT_HOME RUN_DIR WHY [CLASS REPO BASE CHECKED_AT]   move RUN_DIR/wt in
  retained.py prune KIT_HOME DAYS [--repo PATH] [--dry-run]
"""
import errno
import fcntl
import hashlib
import json
import os
import re
import stat
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tidy_policy

NOFOLLOW_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
MAX_AT_DIGITS = 12
NOTE_LIMIT = 1 << 16
CLASSES = tidy_policy.CLASSES


def open_root(kit_home, create, lock=True):
    """The retained folder as a descriptor, locked unless told not to. A link in its place is refused."""
    path = os.path.join(kit_home, 'retained')
    if create:
        os.makedirs(path, exist_ok=True)
    fd = os.open(path, NOFOLLOW_DIR)
    if lock:
        fcntl.flock(fd, fcntl.LOCK_EX)
    return fd, path


def read_note(root_fd, name):
    """The .why note of a copy as a dict; {} when it is missing, not a plain file (a link, a pipe: opened
    without waiting for a writer), longer than a note is, or unreadable."""
    try:
        fd = os.open(name + '.why', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=root_fd)
    except OSError:
        return {}
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return {}
        data = os.read(fd, NOTE_LIMIT + 1)
    except OSError:
        return {}
    finally:
        os.close(fd)
    if len(data) > NOTE_LIMIT:   # a read that hit the limit is not a whole note
        return {}
    note = {}
    for line in data.decode('utf-8', 'replace').splitlines():
        key, sep, value = line.partition('=')
        if sep and key not in note:
            note[key] = value
    return note


def plain_seconds(value, now):
    """A plain, bounded number of seconds that is not in the future, or None."""
    if not re.fullmatch(r'[1-9][0-9]{0,%d}' % (MAX_AT_DIGITS - 1), value or ''):
        return None
    at = int(value)
    return at if at <= now else None


def retained_at(note, now):
    """When the copy was retained, or None. Only a plain, bounded number of seconds that is not
    in the future counts; anything else is an unknown age, and an unknown age is never deleted."""
    return plain_seconds(note.get('retained_at', ''), now)


def copy_class(note):
    """The class hint of a note: leftovers, agent-open or unsaved. A note with keep= says it. A note from
    before classes existed is leftovers when its reason is files the patch does not hold, and unsaved
    otherwise: the old code never checked the patch of a copy it kept for an open agent. A hint is never
    proof: it only says whether kit-tidy tries to settle the copy."""
    if 'keep' in note:
        return note['keep'] if note['keep'] in CLASSES else 'unsaved'
    _, sep, rest = note.get('why', '').partition('kept: ')
    if sep and rest.startswith('files the patch does not hold'):
        return 'leftovers'
    return 'unsaved'


def run_name_of(kit_home, note):
    """The name of the run a copy came from: the note's from= is <kit home>/runs/<run>/wt. None otherwise."""
    wt_parent, last = os.path.split(note.get('from', ''))
    runs, run = os.path.split(wt_parent)
    if last != 'wt' or run in ('', '.', '..'):
        return None
    mine = os.path.join(kit_home, 'runs')
    if os.path.normpath(runs) not in (os.path.normpath(mine), os.path.realpath(mine)):
        return None
    return run


def read_run_file(kit_home, note, filename):
    """The text of <kit home>/runs/<run>/<filename> when the note's from= is that run's wt and the file is a
    plain file reached without following a link; else None."""
    run = run_name_of(kit_home, note)
    if run is None:
        return None
    fds = []
    try:
        fds.append(os.open(os.path.join(kit_home, 'runs'), NOFOLLOW_DIR))
        fds.append(os.open(run, NOFOLLOW_DIR, dir_fd=fds[-1]))
        fds.append(os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fds[-1]))
        if not stat.S_ISREG(os.fstat(fds[-1]).st_mode):
            return None
        return os.read(fds[-1], 1 << 20).decode('utf-8', 'replace')
    except OSError:
        return None
    finally:
        for fd in fds:
            os.close(fd)


def copy_repo(note, kit_home):
    """The repo a copy was made from: repo= in the note; else the run's manifest.json, when the note's
    from= is that run's wt; else None."""
    repo = (note.get('repo') or '').strip()
    if repo:
        return repo
    text = read_run_file(kit_home, note, 'manifest.json')
    if text is None:
        return None
    try:
        value = json.loads(text).get('repo')
    except (ValueError, AttributeError):
        return None
    return value if isinstance(value, str) and value else None


def same_repo(one, other):
    return bool(one) and bool(other) and os.path.realpath(one) == os.path.realpath(other)


def copies(root_fd):
    """Names of the retained copies: real folders directly in the retained folder."""
    names = []
    for name in sorted(os.listdir(root_fd)):
        if name.startswith('.') or name.endswith('.why'):
            continue
        try:
            st = os.lstat(name, dir_fd=root_fd)
        except OSError:
            continue
        if stat.S_ISDIR(st.st_mode):
            names.append(name)
    return names


def disk_usage(parent_fd, name, seen=None):
    """The bytes of disk the entry NAME of PARENT_FD uses, with all that is below it: allocated blocks, not
    lengths (a sparse file takes what it takes), links not followed. A file with several names is counted
    once: SEEN remembers such files, across calls when the caller passes the same set."""
    seen = set() if seen is None else seen
    try:
        st = os.lstat(name, dir_fd=parent_fd)
    except OSError:
        return 0
    if not stat.S_ISDIR(st.st_mode):
        if st.st_nlink > 1:
            if (st.st_dev, st.st_ino) in seen:
                return 0
            seen.add((st.st_dev, st.st_ino))
        return st.st_blocks * 512
    total = st.st_blocks * 512
    try:
        fd = os.open(name, NOFOLLOW_DIR, dir_fd=parent_fd)
    except OSError:
        return total
    try:
        for entry in os.listdir(fd):
            total += disk_usage(fd, entry, seen)
    except OSError:
        pass
    finally:
        os.close(fd)
    return total


def megabytes(size):
    return '%.1f MB' % (size / 1e6)


def retain(kit_home, run_dir, why, keep='', repo='', base='', checked_at=''):
    run_dir = os.path.realpath(run_dir)
    source = os.path.join(run_dir, 'wt')
    if os.path.islink(source) or not os.path.isdir(source):
        return 1
    root_fd, root = open_root(kit_home, True)
    try:
        base_name = os.path.basename(run_dir)
        name, n = base_name, 1
        while True:
            try:
                os.lstat(name, dir_fd=root_fd)
            except FileNotFoundError:
                try:
                    os.lstat(name + '.why', dir_fd=root_fd)
                except FileNotFoundError:
                    break
            n += 1
            name = '%s-%d' % (base_name, n)
        one_line = lambda text: ' '.join((text or '').split())
        lines = ['retained_at=%d' % time.time(),
                 'retained=%s' % time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
                 'from=%s' % source,
                 'keep=%s' % (keep if keep in CLASSES else 'unsaved')]
        if one_line(repo):
            lines.append('repo=%s' % one_line(repo))
        if re.fullmatch(r'[0-9A-Za-z._-]{1,80}', base or ''):
            lines.append('base=%s' % base)
        if re.fullmatch(r'[1-9][0-9]{0,%d}' % (MAX_AT_DIGITS - 1), checked_at or ''):
            lines.append('checked_at=%s' % checked_at)
        lines.append('why=%s' % (one_line(why) or 'run ended'))
        fd = os.open(name + '.why', os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=root_fd)
        try:
            os.write(fd, ('\n'.join(lines) + '\n').encode())
        finally:
            os.close(fd)
        try:
            # One rename: never a copy-and-delete, and never onto anything that has the name, not even an
            # empty folder that appeared since the look above (settle's rename_noreplace).
            import settle   # here, not at the top: settle.py imports this module
            run_fd = os.open(run_dir, NOFOLLOW_DIR)
            try:
                settle.rename_noreplace('wt', name, run_fd, root_fd)
            finally:
                os.close(run_fd)
        except OSError:
            os.unlink(name + '.why', dir_fd=root_fd)
            return 1
        dest = os.path.join(os.path.realpath(root), name)
        note_destination(run_dir, dest)
        print(dest)
        return 0
    finally:
        os.close(root_fd)


def note_destination(run_dir, dest):
    """Write RUN_DIR/retained-at (where the copy went) as a new file under its own name, then rename it
    into place: the run folder can be written by the agent, and nothing here writes through a link that
    may be sitting at that name. Best effort: the copy is already safe."""
    tmp = '.retained-at.%d' % os.getpid()
    try:
        run_fd = os.open(run_dir, NOFOLLOW_DIR)
    except OSError:
        return
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=run_fd)
        try:
            os.write(fd, (dest + '\n').encode())
        finally:
            os.close(fd)
        os.rename(tmp, 'retained-at', src_dir_fd=run_fd, dst_dir_fd=run_fd)
    except OSError:
        try:
            os.unlink(tmp, dir_fd=run_fd)
        except OSError:
            pass
    finally:
        os.close(run_fd)


def is_seen(fd, seen):
    """True when the open folder FD is the one that was looked at as SEEN (a stat), or no look was given."""
    if seen is None:
        return True
    st = os.fstat(fd)
    return (st.st_dev, st.st_ino) == (seen.st_dev, seen.st_ino)


def open_unreadable(parent_fd, name, seen=None):
    """A descriptor for the folder NAME of PARENT_FD when its owner may not read it, after giving the owner
    access through a descriptor of that very folder. It is opened for search only, which reads nothing
    (O_SEARCH; on Linux O_PATH, whose mode is changed through its /proc/self/fd entry: the kernel's own
    name for the open folder), its mode is changed there, and it is opened again from that descriptor. No
    mode is ever changed by name: a name can be swapped for something else between the look and the
    change, and the new mode would then land on that (review 3, finding 10). For the same reason the folder
    that was opened must be the one that was looked at (SEEN) before its mode is touched. Where the system
    has no such descriptor, or gives none for this folder (on macOS: a folder with neither its read nor
    its search bit, mode 000 or 200), the folder is left as it is and the PermissionError says so."""
    closed = PermissionError(errno.EACCES, 'a folder that cannot be opened, and whose mode is not changed by name (%s)' % name, name)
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
        if not is_seen(handle, seen):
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


def open_to_delete(parent_fd, name, seen=None):
    """A descriptor for the folder NAME of PARENT_FD that can be listed and emptied. Never through a link:
    the folder is opened without following one, and its mode is changed through that descriptor, so what
    gets the new mode is what was opened (open_unreadable for a folder that cannot even be opened). SEEN:
    the look (a stat) that said NAME is a folder to delete; when another folder has taken the name since,
    its mode is not touched and nothing in it is deleted (OSError)."""
    try:
        fd = os.open(name, NOFOLLOW_DIR, dir_fd=parent_fd)
    except PermissionError:
        fd = open_unreadable(parent_fd, name, seen)
    try:
        if not is_seen(fd, seen):
            raise changed_error(name)
    except OSError:
        os.close(fd)
        raise
    try:
        mode = stat.S_IMODE(os.fstat(fd).st_mode)
        if mode & 0o700 != 0o700:
            os.fchmod(fd, mode | 0o700)
    except OSError:
        pass   # not ours to change: the unlink below says what could not be removed
    return fd


def other_device(st, top_dev):
    """True when an entry is on another file system than the folder being deleted: a mount point. A
    function of its own so that a test can stand in for a mount."""
    return st.st_dev != top_dev


def mount_error(rel):
    return OSError(errno.EXDEV, 'a folder in it is on another file system (a mount point), which is never entered or deleted (%s)' % rel, rel)


def changed_error(rel):
    return OSError(errno.ESTALE, 'it changed after it was checked (%s)' % rel, rel)


def mark(st):
    """What tells that an entry is still the one that was looked at, untouched: its kind and mode, its
    inode, its size, when it was last written and when it last changed. The last cannot be set back by the
    one who writes."""
    return (st.st_mode, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def folder_seal(entries):
    """One value for a folder's entries ({name: stat}): equal exactly when names and marks are."""
    listed = sorted((name, mark(st)) for name, st in entries.items())
    return hashlib.sha256(repr(listed).encode('utf-8', 'surrogateescape')).digest()


def read_folder(fd, missing_ok=False):
    """{name: stat} of the entries of the open folder FD; links are looked at, never followed."""
    entries = {}
    for entry in os.listdir(fd):
        try:
            entries[entry] = os.lstat(entry, dir_fd=fd)
        except FileNotFoundError:
            if not missing_ok:
                raise
    return entries


def tree_seals(parent_fd, name):
    """What the folder NAME of PARENT_FD looks like, all the way down: {folder, relative ('.' for the top):
    folder_seal of its entries}. Two of these are equal exactly when nothing in the tree was added, removed,
    written or changed in between. Reads only: no link is followed, no mode is changed, and a folder on
    another file system is not entered (OSError, as from delete_tree). OSError when a folder cannot be read."""
    seals = {}

    def walk(fd, rel, top_dev):
        entries = read_folder(fd)
        seals[rel] = folder_seal(entries)
        for entry, st in sorted(entries.items()):
            if not stat.S_ISDIR(st.st_mode):
                continue
            below = entry if rel == '.' else rel + '/' + entry
            if other_device(st, top_dev):
                raise mount_error(below)
            sub = os.open(entry, NOFOLLOW_DIR, dir_fd=fd)
            try:
                walk(sub, below, top_dev)
            finally:
                os.close(sub)

    fd = os.open(name, NOFOLLOW_DIR, dir_fd=parent_fd)
    try:
        walk(fd, '.', os.fstat(fd).st_dev)
    finally:
        os.close(fd)
    return seals


def first_difference(one, other):
    """The first folder (relative) whose seal differs between two tree_seals, or None when they are equal."""
    for rel in sorted(set(one) | set(other)):
        if one.get(rel) != other.get(rel):
            return rel
    return None


def delete_tree(parent_fd, name, missing_ok=False, expect=None):
    """Delete a folder below an open descriptor. Links are removed, never followed; no file's mode is
    touched, and a folder's only through its own descriptor (open_to_delete). A folder on another file
    system than the one being deleted is a mount point: it is not entered, and the deletion stops there
    with an OSError that says so (review 3, finding 10). missing_ok: another run may be deleting the same
    folder; what is already gone is not an error.
    EXPECT (tree_seals of this folder, taken when it was last checked): only what was checked is deleted.
    Each folder is compared with its seal before anything in it goes, and each entry is looked at once more
    right before it goes; anything added or changed since stops the deletion (OSError) with that entry and
    everything not yet deleted still there."""
    try:
        fd = open_to_delete(parent_fd, name)
    except FileNotFoundError:
        if missing_ok:
            return
        raise
    except PermissionError as closed:
        try:
            os.rmdir(name, dir_fd=parent_fd)   # it cannot be opened; when it is empty it needs no opening
        except OSError:
            raise closed
        return
    try:
        top = os.fstat(fd)
        if other_device(top, os.fstat(parent_fd).st_dev):
            raise mount_error(name)
        _empty(fd, '.', top.st_dev, missing_ok, expect)
    finally:
        os.close(fd)
    try:
        os.rmdir(name, dir_fd=parent_fd)
    except FileNotFoundError:
        if not missing_ok:
            raise


def _empty(fd, rel, top_dev, missing_ok, expect):
    """Delete everything in the open folder FD (REL: its path below the folder being deleted)."""
    entries = read_folder(fd, missing_ok)
    if expect is not None and expect.get(rel) != folder_seal(entries):
        raise changed_error(rel)
    for entry, seen in entries.items():
        below = entry if rel == '.' else rel + '/' + entry
        try:
            if expect is not None and mark(os.lstat(entry, dir_fd=fd)) != mark(seen):
                raise changed_error(below)
            if not stat.S_ISDIR(seen.st_mode):
                os.unlink(entry, dir_fd=fd)
                continue
            if other_device(seen, top_dev):
                raise mount_error(below)
            try:
                sub = open_to_delete(fd, entry, seen)   # the folder that was looked at, or nothing
            except PermissionError as closed:
                try:
                    os.rmdir(entry, dir_fd=fd)   # it cannot be opened; when it is empty it needs no opening
                except OSError:
                    raise closed
                continue
            try:
                _empty(sub, below, top_dev, missing_ok, expect)
            finally:
                os.close(sub)
            os.rmdir(entry, dir_fd=fd)
        except FileNotFoundError:
            if not missing_ok:
                raise


def before_move(root_fd, name):
    """Nothing. The moment between the look at a copy and taking it aside, named so a test can act in it."""


def during_delete(path):
    """Nothing. The moment a copy has been taken aside and is about to be deleted, so a test can act in it."""


def prune_one(settle, kit_home, root_fd, root, name, seen, note, now):
    """Delete the copy NAME, which was looked at as SEEN with the note NOTE. Returns '' when it is gone,
    'kept: why' when it turned out not to be the folder that was looked at (it is back where it was), and
    'failed: why' when it could not be taken or deleted (it is where it was, or WHY says where it is)."""
    run = run_name_of(kit_home, note)
    record = os.path.join(kit_home, 'runs', run) if run else ''
    try:
        taken = settle.Taken(root_fd, root, name, record, note.get('repo', ''), note.get('base', ''))
    except settle.Trouble as error:
        return 'failed: %s' % error
    same = (taken.seen.st_dev, taken.seen.st_ino) == (seen.st_dev, seen.st_ino)
    if not same or retained_at(read_note(root_fd, name), now) != retained_at(note, now):
        # Not the copy whose age was read: back with it, whatever it is.
        if taken.put_back():
            return 'kept: it changed while it was being deleted'
        return 'failed: it changed while it was being deleted; what was there is in %s' % taken.path
    during_delete(taken.path)
    try:
        taken.delete()
    except OSError as error:
        # What is left stays in quarantine, recorded as partial: nothing puts it back or deletes it by
        # itself, and the next prune that reaches its age deletes the rest (prune_partial).
        return 'failed: %s; what is left of it is in %s' % (error.strerror or error, taken.path)
    try:
        os.unlink(name + '.why', dir_fd=root_fd)
    except OSError:
        pass
    return ''


def prune_partial(settle, kit_home, root_fd, root, days, repo, dry_run, now):
    """What is left of kept copies whose deletion was cut short (kit-settle lists them as partial). Nothing
    deletes that by itself, so this command does, for those the same DAYS and --repo would have pruned
    whole. The age is the one in the copy's note, which still lies where the copy was; when the note is gone,
    or belongs to a new copy of that name, the time the copy was taken aside. Returns (deleted, kept, failed)."""
    deleted = kept = failed = 0
    try:
        rows = settle.look(root, False)
    except OSError:
        return deleted, kept, failed
    for state, path, was, _record, since, _why in rows:
        if state != 'partial' or os.path.realpath(os.path.dirname(was)) != os.path.realpath(root):
            continue
        name = os.path.basename(was)
        try:
            os.lstat(name, dir_fd=root_fd)
            note = {}            # a new copy has that name now: the note beside it is its own
        except OSError:
            note = read_note(root_fd, name)
        at = retained_at(note, now) if note else plain_seconds(since, now)
        if (repo is not None and not same_repo(repo, copy_repo(note, kit_home))) or at is None or at >= now - days * 86400:
            kept += 1
            continue
        if dry_run:
            print('would delete what is left of %s, %dd, in %s' % (name, (now - at) // 86400, path))
            deleted += 1
            continue
        why = settle.finish(root, path)
        if why:
            print('kit-retained: could not delete what is left of %s: %s' % (name, why), file=sys.stderr)
            failed += 1
            continue
        if note:
            try:
                os.unlink(name + '.why', dir_fd=root_fd)
            except OSError:
                pass
        print('pruned what was left of %s, %dd' % (name, (now - at) // 86400))
        deleted += 1
    return deleted, kept, failed


def prune(kit_home, days, repo=None, dry_run=False):
    """Delete the copies retained more than DAYS days ago, whatever their class (the explicit command)."""
    import settle   # here, not at the top: settle.py imports this module
    try:
        root_fd, root = open_root(kit_home, False, lock=False)
    except OSError:
        print('kit-retained: pruned 0, kept 0')
        return 0
    deleted = kept = failed = 0
    try:
        now = int(time.time())
        if not dry_run:
            try:
                settle.look(root, True)   # what a prune or settle that was killed left: back under its name
            except OSError:
                pass
        for name in copies(root_fd):
            try:
                seen = os.lstat(name, dir_fd=root_fd)
            except OSError:
                continue
            note = read_note(root_fd, name)
            at = retained_at(note, now)
            if repo is not None and not same_repo(repo, copy_repo(note, kit_home)):
                kept += 1
                continue
            if at is None:
                print('kit-retained: age unknown, not pruned: %s' % name, file=sys.stderr)
                kept += 1
                continue
            if at >= now - days * 86400:
                kept += 1
                continue
            line = '%s, %s, %dd, %s' % (name, megabytes(disk_usage(root_fd, name)), (now - at) // 86400, copy_class(note))
            if dry_run:
                print('would delete ' + line)
                deleted += 1
                continue
            before_move(root_fd, name)
            outcome = prune_one(settle, kit_home, root_fd, root, name, seen, note, now)
            if not outcome:
                print('pruned ' + line)
                deleted += 1
            elif outcome.startswith('kept: '):
                print('kit-retained: not deleted: %s: %s' % (name, outcome[6:]), file=sys.stderr)
                kept += 1
            else:
                print('kit-retained: could not delete %s: %s' % (name, outcome[8:]), file=sys.stderr)
                failed += 1
        more = prune_partial(settle, kit_home, root_fd, root, days, repo, dry_run, now)
        deleted, kept, failed = deleted + more[0], kept + more[1], failed + more[2]
    finally:
        os.close(root_fd)
    print('kit-retained: %s %d, kept %d' % ('would prune' if dry_run else 'pruned', deleted, kept))
    return 4 if failed else 0


def whole(text, low, high):
    """A plain decimal number from LOW to HIGH, or None."""
    if not re.fullmatch(r'[0-9]{1,6}', text or ''):
        return None
    value = int(text, 10)
    return value if low <= value <= high else None


def options(args, valued, flags):
    """{option: value} for the options in VALUED (they take one value) and FLAGS (they do not), each at
    most once; None when anything else is there."""
    found, i = {}, 0
    while i < len(args):
        arg = args[i]
        if arg in found:
            return None
        if arg in valued and i + 1 < len(args):
            found[arg] = args[i + 1]
            i += 2
        elif arg in flags:
            found[arg] = True
            i += 1
        else:
            return None
    return found


def main(argv):
    if len(argv) >= 5 and argv[1] == 'retain' and len(argv) <= 9:
        return retain(*argv[2:])
    if len(argv) >= 4 and argv[1] == 'prune':
        days = whole(argv[3], 1, 999999)
        found = options(argv[4:], ('--repo',), ('--dry-run',))
        if days is not None and found is not None:
            return prune(argv[2], days, found.get('--repo'), '--dry-run' in found)
    return 2


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv))
    except OSError as error:
        print('kit-retained: %s' % error, file=sys.stderr)
        sys.exit(4)
