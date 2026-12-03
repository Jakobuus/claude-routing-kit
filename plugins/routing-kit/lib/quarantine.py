#!/usr/bin/env python3
"""The .settling protocol: take a copy aside, record and lock it, recover whole copies.

A deleting marker means the copy may be partial: recovery never puts it back or deletes it.
Unknown entries stay for a person to inspect. Taken writes a locked, fsynced record before its
atomic no-replace move, then checks identity. Restoration also uses an atomic no-replace move.
On-disk records and markers also serve retained prune; this module makes no patch proof.
Python 3.9, standard library only.
"""
import errno
import fcntl
import json
import os
import secrets
import stat
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import safe_fs

NOFOLLOW_DIR = safe_fs.NOFOLLOW_DIR
QUARANTINE = '.settling'
RECORD_SUFFIX, DELETING_SUFFIX, TEMP_PREFIX = '.json', '.deleting', '.tmp.'
PROVED_SUFFIX = '.proved'   # what an earlier version wrote before it deleted: deleting may have begun
RECORD_LIMIT = 1 << 16


class Trouble(Exception):
    """A step of settle itself could not be done."""


def one_line(text):
    return ' '.join(str(text).split())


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
            safe_fs.rename_noreplace(name, self.entry, parent_fd, self.q_fd)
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
        if held is None or not safe_fs.same(held, self.seen) or not safe_fs.same(by_path, self.seen):
            raise Trouble('the copy was replaced by something else while it was being settled')

    def put_back(self):
        """Move the copy back under its old name, which never replaces anything: when that name is taken, by
        whatever, or the move fails, this returns False and the copy stays where it is, with its record, for
        `recover` and for a person."""
        try:
            safe_fs.rename_noreplace(self.entry, self.name, self.q_fd, self.parent_fd)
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

    def delete_sealed(self, seal, skipped=None):
        """Delete a copy with the seal returned by its proof."""
        self._delete(safe_fs.delete_sealed, seal, skipped)

    def delete_disposable(self):
        """Delete a copy on the owner's explicit prune request."""
        self._delete(safe_fs.delete_disposable)

    def _delete(self, delete, *args):
        try:
            if not self.deleting:
                self.mark_deleting()
            delete(self.q_fd, self.entry, *args)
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
            safe_fs.rename_noreplace(name, fields['name'], q_fd, parent_fd)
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
                    safe_fs.delete_disposable(q_fd, name)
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

