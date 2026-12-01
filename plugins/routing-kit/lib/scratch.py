#!/usr/bin/env python3
"""Scratch folders: register where agents leave scratch, scan it, delete only what is provably unneeded.

  scratch.py KIT_HOME register --root DIR --owner NAME [--in-use-cmd CMD] [--min-age MIN]
  scratch.py KIT_HOME unregister --root DIR
  scratch.py KIT_HOME roots
  scratch.py KIT_HOME scan [--root DIR] [--json]
  scratch.py KIT_HOME clean [--root DIR] [--apply]
  scratch.py KIT_HOME clean --item PATH [--apply]
  scratch.py KIT_HOME dir
  scratch.py KIT_HOME new NAME
  scratch.py KIT_HOME report
  scratch.py KIT_HOME free-check --min-gb N

Deletion happens only for the direct children of a registered root and for empty folders below it, only
when nothing says they are needed (see decide()), and only after the path is resolved and checked to
sit strictly inside a registered root. Links are never followed, and no deletion enters another filesystem.
Every deletion is logged.
The kit's own folder for throwaway clones (<home>/.cache/routing-kit/scratch) is an ordinary root, made by
`new`; `clean --item` deletes one direct child of that folder at once, and of no other root.
Exit: 0 done, 2 bad usage or refused root, 3 disk low (free-check), 4 something could not be deleted.
"""
import contextlib
import datetime
import fcntl
import re
import json
import os
import pwd
import secrets
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time

DEFAULT_MIN_AGE = 30
HOLD = '.kit-scratch-trash'  # inside a root: where an item taken out waits, out of reach, until its identity is checked
VERIFIED = '.kit-scratch-verified'  # inside a root: only items whose identity was checked; any clean may delete these
HOLDING = (HOLD, VERIFIED)  # never candidates
NOFOLLOW_DIR = os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0) | getattr(os, 'O_NOFOLLOW', 0)
LSOF_TIMEOUT = 2
DEEP_LSOF_TIMEOUT = 120
SWEEP_LSOF_TIMEOUT = 20  # per item in a sweep over many items; --item (one item asked for) gets the longer limit
IN_USE_TIMEOUT = 60
GIT_TIMEOUT = 120
GB = 1e9

SYSTEM_PREFIXES = ('/bin', '/sbin', '/usr', '/etc', '/System', '/Library', '/Applications', '/dev',
                   '/proc', '/sys', '/boot', '/lib', '/lib32', '/lib64', '/private/etc', '/opt/homebrew')
BROAD_EXACT = ('/tmp', '/var', '/private', '/private/tmp', '/private/var', '/var/tmp', '/private/var/tmp',
               '/var/folders', '/private/var/folders', '/Users', '/home', '/Volumes', '/mnt', '/opt', '/root')


def die(code, msg):
    sys.stderr.write(msg + '\n')
    sys.exit(code)


def usage():
    die(2, 'usage: kit-scratch register --root DIR --owner NAME [--in-use-cmd CMD] [--min-age MIN]\n'
           '                            [--nested-git protect|discard]\n'
           '       kit-scratch unregister --root DIR\n'
           '       kit-scratch roots\n'
           '       kit-scratch scan [--root DIR] [--json]\n'
           '       kit-scratch clean [--root DIR] --apply\n'
           '       kit-scratch clean --item PATH [--apply]\n'
           '       kit-scratch dir\n'
           '       kit-scratch new NAME\n'
           '       kit-scratch report\n'
           '       kit-scratch free-check --min-gb N')


# Test mode exists only when tests/kit-scratch-test imports this module and sets TEST_MODE. The installed
# command never sets it, and it unsets every KIT_SCRATCH_* variable before running this file.
TEST_MODE = False


def test_root():
    """Test mode: KIT_SCRATCH_TEST_ROOT names a temp folder. Only then are the test hooks honored, and then
    every registered root must lie inside it. Returns the resolved folder, or None outside test mode."""
    if not TEST_MODE:
        return None
    v = os.environ.get('KIT_SCRATCH_TEST_ROOT', '')
    if not v:
        return None
    real = os.path.realpath(v)
    ok = False
    for base in ('/tmp', '/private/tmp', '/private/var/folders', '/var/folders'):
        b = os.path.realpath(base)
        if real != b and inside(real, b):
            ok = True
    if not ok or not os.path.isdir(real):
        die(2, 'kit-scratch: KIT_SCRATCH_TEST_ROOT must be an existing folder inside the temp area')
    return real


def home():
    """The account's home from the password database, never from $HOME. In test mode a $HOME that lies inside
    the test root is used instead."""
    t = test_root()
    if t:
        h = os.path.realpath(os.environ.get('HOME', ''))
        if inside(h, t):
            return h
    return os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir)


def hook(name):
    """A test hook's value, only in test mode."""
    return os.environ.get(name, '') if test_root() else ''


def now():
    v = hook('KIT_SCRATCH_NOW')
    if v:
        try:
            return float(v)
        except ValueError:
            die(2, 'kit-scratch: KIT_SCRATCH_NOW must be an epoch number')
    return time.time()


def esc(s):
    """One line, no control characters: for logs and listings."""
    return s.replace('\\', '\\\\').replace('\n', '\\n').replace('\r', '\\r').replace('\t', '\\t')


def gb(n):
    return '%.2f GB' % (n / GB)


def inside(path, root):
    """Strictly inside root (not equal). Both must already be resolved."""
    r = root.rstrip(os.sep) + os.sep
    return path.startswith(r) and len(path) > len(r)


def related(a, b):
    """Equal, or one is a parent of the other."""
    return a == b or inside(a, b) or inside(b, a)


# ---- registry ---------------------------------------------------------------------------------

def registry_path(kit_home):
    # fixed place under the account's home; only test mode may point elsewhere (inside the test root)
    v = hook('KIT_SCRATCH_REGISTRY')
    if v:
        t = test_root()
        if not inside(os.path.realpath(os.path.dirname(v)) + os.sep + os.path.basename(v), t):
            die(2, 'kit-scratch: the test registry must lie inside the test root')
        return v
    return os.path.join(home(), '.config', 'routing-kit', 'scratch-roots.json')


def load_registry(kit_home):
    p = registry_path(kit_home)
    try:
        st = os.lstat(p)
    except FileNotFoundError:
        return []
    except OSError:
        die(4, 'kit-scratch: cannot read the registry; nothing was touched')
    if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
        die(4, 'kit-scratch: the registry is not a regular file owned by you; nothing was touched')
    try:
        with open(p) as f:
            data = json.load(f)
    except (OSError, ValueError):
        die(4, 'kit-scratch: cannot read %s (not valid JSON); nothing was touched' % p)
    if not isinstance(data, list):
        die(4, 'kit-scratch: %s is not a list; nothing was touched' % p)
    return data


def save_registry(kit_home, entries):
    p = registry_path(kit_home)
    try:
        if os.path.islink(p):
            die(4, 'kit-scratch: the registry is a symlink; nothing was written')
    except OSError:
        pass
    d = os.path.dirname(p) or '.'
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix='.scratch-roots.', dir=d)
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump(entries, f, indent=2)
            f.write('\n')
        os.replace(tmp, p)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


PROTECTED_HOME = ('Vault', 'Developer', 'Developer/Projects', 'Desktop', 'Documents', 'Downloads',
                  '.claude', '.codex', '.config', '.ssh')


def protected_paths():
    hm = home()
    out = [os.path.realpath(os.path.join(hm, h)) for h in PROTECTED_HOME]
    extra = hook('KIT_SCRATCH_PROTECTED')
    out += [os.path.realpath(x) for x in extra.split(':') if x.startswith('/')]
    return out


ALLOWED_HOME_BASES = ('.local/state', '.cache', '.config/routing-kit/runs', 'Vault-wt', 'Developer/worktrees',
                      '.paseo/worktrees', 'Developer/Projects/routing-kit-wt')
TEMP_BASES = ('/tmp', '/private/tmp', '/private/var/folders', '/var/folders')


def owned_regular(p):
    """True for a regular file owned by this user that is not a symlink."""
    try:
        st = os.lstat(p)
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid()


def allowed_bases():
    """Folders a root must lie strictly inside: fixed bases under home, the system temp area, and the owner's
    optional list in ~/.config/routing-kit/scratch-bases (one absolute path per line)."""
    hm = home()
    out = [os.path.realpath(os.path.join(hm, b)) for b in ALLOWED_HOME_BASES]
    tb = hook('KIT_SCRATCH_TEST_TEMP_BASE')
    out += [os.path.realpath(tb)] if tb else [os.path.realpath(b) for b in TEMP_BASES]
    return out + owner_bases()


def owner_bases():
    """The owner's own list in ~/.config/routing-kit/scratch-bases. A folder he lists is itself scratch, so it may
    also be registered as a root as a whole (built-in bases may not: only folders inside them)."""
    hm = home()
    out = []
    lst = os.path.join(hm, '.config', 'routing-kit', 'scratch-bases')
    if owned_regular(lst):
        try:
            with open(lst) as f:
                lines = f.read().split('\n')
        except OSError:
            lines = []
        for l in lines:
            l = l.strip()
            if l.startswith('/') and not l.startswith('#'):
                b = os.path.realpath(l)
                if b != '/' and b != hm and not inside(hm, b):
                    out.append(b)
    return out


def refuse_reason(root):
    """Why this (already resolved) root may not be used, or None."""
    hm = home()
    if root == '/':
        return 'it is the whole disk'
    if root == hm:
        return 'it is the home folder'
    if inside(hm, root):
        return 'it contains the home folder'
    if root in BROAD_EXACT:
        return 'it is a system or shared folder'
    for pre in SYSTEM_PREFIXES:
        if root == pre or inside(root, pre):
            return 'it is under a system folder (%s)' % pre
    for pr in protected_paths():
        if root == pr or inside(pr, root):
            return 'it is or contains a protected folder (%s)' % pr
    if os.path.lexists(os.path.join(root, '.git')):
        return 'it is itself a git checkout or worktree'
    t = test_root()
    if t and not inside(root, t):
        return 'test mode: it lies outside the test root'
    if not any(inside(root, b) for b in allowed_bases()) and root not in owner_bases():
        return 'it is not inside an allowed base folder'
    return None


def parse_opts(args, spec):
    """spec: option -> 1 (takes a value) or 0 (flag). Unknown or repeated options are usage errors."""
    out = {}
    i = 0
    while i < len(args):
        a = args[i]
        if a not in spec or a in out:
            usage()
        if spec[a]:
            if i + 1 >= len(args):
                usage()
            out[a] = args[i + 1]
            i += 2
        else:
            out[a] = True
            i += 1
    return out


def identity(path):
    """(device, inode, creation time in whole seconds or None) of path itself, never following a link. The
    device number of one disk changes between restarts on macOS, so the creation time is what tells a folder
    apart where the platform has one. Test hooks (test mode only): KIT_SCRATCH_DEV_SHIFT is added to the
    device number, KIT_SCRATCH_NO_BIRTH acts as a platform without a creation time."""
    return identity_st(os.lstat(path))


def identity_st(st):
    """identity() for a stat result (lstat of a path, or fstat of an open folder)."""
    dev = st.st_dev
    shift = hook('KIT_SCRATCH_DEV_SHIFT')
    if shift:
        try:
            dev += int(shift)
        except ValueError:
            die(2, 'kit-scratch: KIT_SCRATCH_DEV_SHIFT must be a whole number')
    birth = None
    if hasattr(st, 'st_birthtime') and not hook('KIT_SCRATCH_NO_BIRTH'):
        birth = int(st.st_birthtime)
    return dev, st.st_ino, birth


def is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def identity_problem(e, st):
    """(why not, creation time to write into the entry or None) for a registry entry whose folder exists.
    With a recorded creation time the inode and that time must match and the device number is ignored; without
    one the device and inode must match as before, and a full match on a platform with a creation time earns
    the entry one (so it survives the next restart)."""
    if not is_int(e.get('ino')):
        return 'no identity was recorded; register it again', None
    dev, ino, birth = identity_st(st)
    if is_int(e.get('birth')) and birth is not None:
        if (ino, birth) != (e['ino'], e['birth']):
            return 'it is not the folder that was registered (replaced)', None
        return None, None
    if not is_int(e.get('dev')):
        return 'no identity was recorded; register it again', None
    if (dev, ino) == (e['dev'], e['ino']):
        return None, (birth if 'birth' not in e else None)
    if ino == e['ino'] and 'birth' not in e:
        return ("the disk's device number changed (it does after a restart) and no creation time was "
                'recorded; register it again'), None
    return 'it is not the folder that was registered (replaced)', None


def make_entry(root, st, owner, min_age, nested_git='protect', in_use_cmd=''):
    dev, ino, birth = identity_st(st)
    entry = {'root': root, 'owner': owner, 'min_age_minutes': min_age, 'dev': dev, 'ino': ino}
    if birth is not None:
        entry['birth'] = birth
    if in_use_cmd:
        entry['in_use_cmd'] = in_use_cmd
    if nested_git == 'discard':
        entry['nested_git'] = 'discard'
    return entry


def folder_ids(path):
    """(device, inode) of a folder and of every folder above it, as the kernel resolves the path. On a
    case-insensitive disk two spellings of one folder give the same list, which path strings never do."""
    ids, p = [], path
    for _ in range(200):
        try:
            st = os.stat(p)
        except OSError:
            return ids
        key = (st.st_dev, st.st_ino)
        if ids and ids[-1] == key:
            break
        ids.append(key)
        p = os.path.join(p, '..')
    return ids


def nested_conflict(entries, root):
    """Why root may not be registered next to the other entries, or None. Folders that exist are compared by
    what they are (same folder under another spelling, one inside the other), not by their path strings."""
    mine = folder_ids(root)
    for e in entries:
        er = e.get('root') if isinstance(e, dict) else None
        if not isinstance(er, str) or er == root:
            continue
        if inside(er, root):
            return '%s contains the registered root %s' % (root, er)
        if inside(root, er):
            return '%s is inside the registered root %s' % (root, er)
        theirs = folder_ids(er) if os.path.isabs(er) else []
        if mine and theirs:
            if mine[0] == theirs[0]:
                return '%s is the same folder as the registered root %s' % (root, er)
            if theirs[0] in mine[1:]:
                return '%s is inside the registered root %s' % (root, er)
            if mine[0] in theirs[1:]:
                return '%s contains the registered root %s' % (root, er)
    return None


@contextlib.contextmanager
def registry_lock(kit_home):
    """Every change of the registry is one read-check-modify-write under this exclusive lock, so two writers
    (register, unregister, new, the creation-time upgrade) can never undo each other with an old snapshot."""
    p = registry_path(kit_home) + '.lock'
    os.makedirs(os.path.dirname(p) or '.', exist_ok=True)
    fd = os.open(p, os.O_RDWR | os.O_CREAT | getattr(os, 'O_NOFOLLOW', 0), 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def cmd_register(kit_home, args):
    opts = parse_opts(args, {'--root': 1, '--owner': 1, '--in-use-cmd': 1, '--min-age': 1, '--nested-git': 1})
    if '--root' not in opts or not opts.get('--owner'):
        usage()
    raw = opts['--root']
    if not os.path.isabs(raw):
        die(2, 'kit-scratch: the root must be an absolute path')
    min_age = DEFAULT_MIN_AGE
    if '--min-age' in opts:
        v = opts['--min-age']
        if not v.isdigit() or len(v) > 7 or int(v) < 1:
            die(2, 'kit-scratch: --min-age is a whole number of minutes, 1 or more')
        min_age = int(v)
    if opts.get('--nested-git', 'protect') not in ('protect', 'discard'):
        die(2, 'kit-scratch: --nested-git is protect or discard')
    root = os.path.realpath(raw)  # a symlinked root is registered by what it points at
    if not os.path.isdir(root):
        die(2, 'kit-scratch: not a folder: %s' % raw)
    why = refuse_reason(root)
    if why:
        die(2, 'kit-scratch: refused: %s is not allowed as a scratch root: %s' % (root, why))
    with registry_lock(kit_home):
        entries = load_registry(kit_home)
        clash = nested_conflict(entries, root)
        if clash:
            die(2, 'kit-scratch: refused: ' + clash)
        entry = make_entry(root, os.lstat(root), opts['--owner'], min_age, opts.get('--nested-git', 'protect'),
                           opts.get('--in-use-cmd', ''))
        entries = [e for e in entries if not (isinstance(e, dict) and e.get('root') == root)]
        entries.append(entry)
        save_registry(kit_home, entries)
    print('kit-scratch: registered %s (owner %s, min age %d min)' % (root, opts['--owner'], min_age))
    return 0


def cmd_unregister(kit_home, args):
    opts = parse_opts(args, {'--root': 1})
    if '--root' not in opts:
        usage()
    root = os.path.realpath(opts['--root'])
    with registry_lock(kit_home):
        entries = load_registry(kit_home)
        keep = [e for e in entries if not (isinstance(e, dict) and e.get('root') in (root, opts['--root']))]
        if len(keep) == len(entries):
            die(2, 'kit-scratch: not a registered root: %s' % opts['--root'])
        save_registry(kit_home, keep)
    print('kit-scratch: unregistered %s' % root)
    return 0


def cmd_roots(kit_home, args):
    if args:
        usage()
    entries = [e for e in load_registry(kit_home) if isinstance(e, dict)]
    if not entries:
        print('kit-scratch: 0 registered roots')
        return 0
    for e in entries:
        print('%s\towner %s\tmin age %s min\tin-use command: %s\tnested git: %s' % (
            esc(str(e.get('root'))), esc(str(e.get('owner'))), e.get('min_age_minutes', DEFAULT_MIN_AGE),
            'yes' if e.get('in_use_cmd') else 'no', 'discard' if e.get('nested_git') == 'discard' else 'protect'))
    return 0


def valid_roots(kit_home, only=None, upgrade=False):
    """Registered roots that are safe to work on. Bad entries are reported on stderr and skipped, never
    worked on. Returns (roots, number of problems). only: a resolved root path; every other entry is then
    passed over silently. upgrade=True (only for commands that change things anyway): an old entry (no
    creation time) that matches fully gets one written into the registry here, in one atomic save. A preview
    (scan, report, clean without --apply) never writes a file."""
    roots, problems = [], 0
    entries = load_registry(kit_home)
    upgrades = []
    for e in entries:
        if only is not None and not (isinstance(e, dict) and e.get('root') == only):
            continue
        if not isinstance(e, dict) or not isinstance(e.get('root'), str) or not os.path.isabs(e['root']):
            sys.stderr.write('kit-scratch: skipped a registry entry without an absolute root\n')
            problems += 1
            continue
        stored = e['root']
        resolved = os.path.realpath(stored)
        why = None
        add_birth = None
        if os.path.lexists(stored):
            if os.path.islink(stored) or resolved != stored:
                why = 'it is now a symlink or resolves somewhere else'
            else:
                why, add_birth = identity_problem(e, os.lstat(stored))
        why = why or refuse_reason(resolved)
        if why:
            sys.stderr.write('kit-scratch: skipped root %s: %s\n' % (esc(stored), why))
            problems += 1
            continue
        if add_birth is not None:
            upgrades.append((dict(e), add_birth))
        ma = e.get('min_age_minutes', DEFAULT_MIN_AGE)
        if isinstance(ma, bool) or not isinstance(ma, int) or ma < 1:
            ma = DEFAULT_MIN_AGE
        roots.append({'root': resolved, 'owner': str(e.get('owner') or '?'), 'min_age': ma,
                      'in_use_cmd': e.get('in_use_cmd') if isinstance(e.get('in_use_cmd'), str) else '',
                      'nested_git': 'discard' if e.get('nested_git') == 'discard' else 'protect',
                      'kit': e.get('kit') is True, 'entry': e})
    if upgrades and upgrade:
        record_birth(kit_home, upgrades)
    return roots, problems


def record_birth(kit_home, upgrades):
    """Write creation times into old entries. Under the registry lock, on a fresh read, and only into an entry
    that is still the one that was checked: a root the owner unregistered meanwhile stays unregistered."""
    try:
        with registry_lock(kit_home):
            entries = load_registry(kit_home)
            changed = False
            for old, birth in upgrades:
                for e in entries:
                    if (isinstance(e, dict) and e.get('root') == old.get('root') and 'birth' not in e
                            and (e.get('dev'), e.get('ino')) == (old.get('dev'), old.get('ino'))):
                        e['birth'] = birth
                        changed = True
            if changed:
                save_registry(kit_home, entries)
    except OSError as ex:
        sys.stderr.write('kit-scratch: could not record creation times in the registry: %s\n' % ex)


# ---- looking at things ------------------------------------------------------------------------

class Tree(object):
    def __init__(self):
        self.size = 0
        self.newest = 0.0
        self.empties = []       # [path, newest mtime] topmost folders with no files in them
        self.gits = []          # folders that hold a .git entry (checkouts, worktrees), at any depth
        self.git_ids = {}       # the same folders: path -> (device, inode) as scanned
        self.seen = set()


def folder_key(path):
    """(device, inode) of a folder itself, never following a link; None when it cannot be read."""
    try:
        st = os.lstat(path)
    except OSError:
        return None
    return (st.st_dev, st.st_ino)


def walk(path, t, top=False, collect=True):
    """Newest mtime and file count below path; adds sizes to t and collects empty subtrees. Never follows
    links."""
    try:
        newest = os.lstat(path).st_mtime
    except OSError:
        return 0.0, 1
    nfiles = 0
    start = len(t.empties)
    try:
        entries = list(os.scandir(path))
    except OSError:
        return newest, 1  # unreadable: never call it empty
    for e in entries:
        try:
            est = e.stat(follow_symlinks=False)
        except OSError:
            nfiles += 1
            continue
        key = (est.st_dev, est.st_ino)
        if key not in t.seen:
            t.seen.add(key)
            t.size += est.st_blocks * 512
        if e.name == '.git' and collect:
            t.gits.append(path)
            t.git_ids[path] = folder_key(path)
        if stat.S_ISDIR(est.st_mode):
            # never offer folders inside a .git folder: git needs its empty refs/ and objects/ folders
            cn, cf = walk(e.path, t, collect=collect and e.name != '.git')
            newest = max(newest, cn)
            nfiles += cf
        else:
            nfiles += 1
            newest = max(newest, est.st_mtime)
    if nfiles == 0 and not top and collect:
        del t.empties[start:]
        t.empties.append([path, newest])
    return newest, nfiles


def describe(path):
    """Look at one direct child of a root without following a link."""
    st = os.lstat(path)
    d = {'dev': st.st_dev, 'ino': st.st_ino, 'link': stat.S_ISLNK(st.st_mode),
         'isdir': stat.S_ISDIR(st.st_mode), 'size': st.st_blocks * 512, 'newest': st.st_mtime,
         'files': 1, 'empties': [], 'gits': [], 'git_ids': {}}
    if d['isdir']:
        t = Tree()
        t.seen.add((st.st_dev, st.st_ino))
        t.size = st.st_blocks * 512
        newest, nfiles = walk(path, t, top=True)
        d['size'] = t.size
        d['newest'] = newest
        d['files'] = nfiles
        d['empties'] = t.empties
        d['gits'] = t.gits
        d['git_ids'] = t.git_ids
    return d


def lsof_bin():
    v = hook('KIT_SCRATCH_LSOF')
    if v:
        return v
    return shutil.which('lsof') or ('/usr/sbin/lsof' if os.access('/usr/sbin/lsof', os.X_OK) else '')


def run(cmd, timeout, cwd=None, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=timeout,
                           cwd=cwd, env=env, universal_newlines=True, errors='replace')
        return p.returncode, p.stdout
    except (subprocess.TimeoutExpired, OSError):
        return None, ''


def run_full(cmd, timeout):
    """(exit code, stdout, stderr), or (None, '', '') when it timed out or could not start."""
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
                           universal_newlines=True, errors='replace')
        return p.returncode, p.stdout, p.stderr
    except (subprocess.TimeoutExpired, OSError):
        return None, '', ''


def lsof_answer(cmd, timeout):
    """'open', 'free' or 'unknown' for an lsof -t query. Real lsof exits 1 both for "nothing matched" and for a
    usage error (which it prints on stderr), and for a match with +D, so the exit status alone says nothing:
    open means process numbers came back (every line a number); free means exit 1 with no output at all, not even
    on stderr; anything else, a timeout, a message, another exit status, cannot be told, and unknown is kept."""
    code, out, err = run_full(cmd, timeout)
    if code is None:
        return 'unknown'
    lines = [l for l in out.split('\n') if l.strip()]
    if lines:
        return 'open' if all(l.strip().isdigit() for l in lines) else 'unknown'
    if code == 1 and not err.strip():
        return 'free'
    return 'unknown'


class OpenCheck(object):
    """Cheap 'is a process using this?': one snapshot of every process's working folder, plus lsof on the
    candidate itself (the sweep never uses lsof +D, which walks the whole tree). Whatever cannot be answered in
    a couple of seconds is 'unknown', and unknown is kept. A process listing that failed is not a snapshot: only
    exit 0 with nothing on stderr counts. Exit 1 with some output may be a partial list, so it does not.
    deep=True is for the one item somebody asked to delete now: it also asks about every open file below the
    item (lsof +D) and may take longer."""

    def __init__(self, deep=False):
        self.bin = lsof_bin()
        self.deep = deep
        self.cwds = None
        if self.bin:
            code, out, err = run_full([self.bin, '-w', '-d', 'cwd', '-Fn'], LSOF_TIMEOUT)
            if code == 0 and not err.strip():
                self.cwds = [l[1:] for l in out.split('\n') if l.startswith('n/')]

    def snapshot_ok(self):
        return self.cwds is not None

    def cwd_hit(self, path):
        # a process working AT or INSIDE the candidate; one working in a parent of it does not matter
        return any(c == path or inside(c, path) for c in (self.cwds or []))

    def open_state(self, path):
        """'open', 'free' or 'unknown' for the folder or file itself (and, deep, everything below it)."""
        if not self.bin:
            return 'unknown'
        if self.deep:
            return below_state(self.bin, path, deep_timeout())
        return lsof_answer([self.bin, '-w', '-t', '--', path], LSOF_TIMEOUT)


def below_state(binary, path, timeout):
    """'open', 'free' or 'unknown' for path and every file open anywhere below it (lsof +D for a folder)."""
    below = stat.S_ISDIR(os.lstat(path).st_mode) if os.path.lexists(path) else False
    # lsof wants the folder directly after +D (a -- in between is a usage error)
    cmd = [binary, '-w', '-t', '+D', path] if below else [binary, '-w', '-t', '--', path]
    return lsof_answer(cmd, timeout)


def deep_timeout():
    v = hook('KIT_SCRATCH_DEEP_TIMEOUT')
    try:
        return float(v) if v else DEEP_LSOF_TIMEOUT
    except ValueError:
        die(2, 'kit-scratch: KIT_SCRATCH_DEEP_TIMEOUT must be a number of seconds')


def sweep_timeout():
    v = hook('KIT_SCRATCH_SWEEP_TIMEOUT')
    try:
        return float(v) if v else SWEEP_LSOF_TIMEOUT
    except ValueError:
        die(2, 'kit-scratch: KIT_SCRATCH_SWEEP_TIMEOUT must be a number of seconds')


def check_below(it, path):
    """The last look before an item is taken out, for every deleting command: is any file below it (or it
    itself) open? (ok, why not). Only a recognised complete 'nothing open' lets it go; the item that somebody
    asked for by name gets the longer time limit, an item of a sweep the shorter one."""
    binary = lsof_bin()
    if not binary:
        return False, 'open-check unknown (lsof is not available)'
    limit = deep_timeout() if it.get('deep') else sweep_timeout()
    state = below_state(binary, path, limit)
    if state == 'open':
        return False, 'open by a process (a file below it is open)'
    if state == 'unknown':
        return False, 'open-check unknown (the check for open files below it failed or took longer than %g s)' % limit
    return True, ''


def in_use_paths(r):
    """Set of absolute paths to keep, or None when the root's in-use command failed."""
    if not r['in_use_cmd']:
        return set()
    env = dict(os.environ, HOME=home())  # the in-use command sees the real home, never a test one
    code, out = run(['/bin/sh', '-c', r['in_use_cmd']], IN_USE_TIMEOUT, env=env)
    if code != 0:
        return None
    paths = set()
    for line in out.split('\n'):
        if not line or not os.path.isabs(line):
            continue
        paths.add(line.rstrip('/') or '/')
        paths.add(os.path.realpath(line))
    return paths


def item(path, size, action, reason, kind):
    return {'path': path, 'bytes': size, 'action': action, 'reason': reason, 'kind': kind}


def git_env():
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update({'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_TERMINAL_PROMPT': '0',
                'GIT_NO_LAZY_FETCH': '1', 'GIT_ATTR_NOSYSTEM': '1', 'GIT_PROTOCOL_FROM_USER': '0'})
    return env


SAFE_GIT = ['--no-optional-locks', '-c', 'core.fsmonitor=false', '-c', 'core.hooksPath=/dev/null',
            '-c', 'core.untrackedCache=false', '-c', 'core.attributesFile=/dev/null',
            '-c', 'protocol.allow=never', '-c', 'core.sshCommand=false', '-c', 'core.askPass=false',
            '-c', 'log.showSignature=false', '-c', 'gpg.program=false',
            '-c', 'gpg.ssh.program=false', '-c', 'gpg.x509.program=false']


def safe_git(where, args, timeout=60):
    """Run git on a repository found inside scratch without letting that repository's own settings run code:
    no system or global config, no prompts, no fsmonitor, no hooks, no optional locks, and any clean, smudge or
    process filter named in its config is switched off. where is ('-C', dir) or ('--git-dir', gitdir). Never a
    network operation. Returns (exit code or None, output)."""
    env = git_env()
    cfg = run(['git'] + SAFE_GIT + list(where) + ['config', '--list', '--includes', '-z'], timeout, env=env)
    extra = []
    if cfg[0] == 0:
        for rec in cfg[1].split('\0'):
            key = rec.split('\n', 1)[0]
            m = re.match(r'^filter\.(.+)\.(clean|smudge|process)$', key)
            if m:
                extra += ['-c', key + '=', '-c', 'filter.%s.required=false' % m.group(1)]
    return run(['git'] + SAFE_GIT + extra + list(where) + list(args), timeout, env=env)


def unpushed_work(path):
    """True when a git checkout or worktree holds work that exists nowhere else, or when that cannot be told."""
    w = ('-C', path)
    code, out = safe_git(w, ['status', '--porcelain', '--ignore-submodules=all'])
    if code != 0 or out.strip():
        return True
    code, out = safe_git(w, ['stash', 'list', '--no-show-signature'])
    if code != 0 or out.strip():
        return True
    code, out = safe_git(w, ['log', '--no-show-signature', '--branches', 'HEAD', '--not', '--remotes', '-1', '--format=%H'])
    return code != 0 or bool(out.strip())


def decide(d, path, used, cutoff, r, oc, direct):
    """('delete'|'keep', reason). Any doubt keeps it."""
    if used is None:
        return 'keep', 'in-use command failed'
    for p in used:  # a link is judged by its own path: removing it never touches its target
        if related(path, p):
            return 'keep', 'in use (listed by the in-use command)'
    if d['newest'] > cutoff:
        return 'keep', 'younger than %d min' % r['min_age']
    if not oc.snapshot_ok():
        return 'keep', 'open-check unknown'
    if not d.get('link') and oc.cwd_hit(path):
        return 'keep', 'open by a process'
    if direct:
        state = oc.open_state(path)
        if state == 'open':
            return 'keep', 'open by a process'
        if state == 'unknown':
            return 'keep', 'open-check unknown'
    if direct and d.get('isdir') and not d.get('link') and r.get('nested_git') != 'discard':
        for g in d.get('gits', []):
            if unpushed_work(g):
                rel = os.path.relpath(g, path)
                return 'keep', 'unpushed git work in %s' % rel
    return 'delete', 'not in use, older than %d min' % r['min_age']


def unverified_notes(root):
    """Lines for everything an interrupted clean, an older version or a person left in the holding folders that
    this tool never showed to be an item it checked: in the first folder anything, in the second whatever carries
    no matching record. Looked at only, never touched: a person decides what they are."""
    out = []
    hold = os.path.join(root, HOLD)
    try:
        if stat.S_ISDIR(os.lstat(hold).st_mode):
            out += ['left unverified by an interrupted clean: %s' % esc(os.path.join(hold, n))
                    for n in sorted(os.listdir(hold))]
    except OSError:
        pass
    try:
        vfd = os.open(os.path.join(root, VERIFIED), NOFOLLOW_DIR)
    except OSError:
        return out
    try:
        for name, state in verified_state(vfd):
            if state == 'unproven':
                out.append('in the verified folder without a record that matches it, kept: %s'
                           % esc(os.path.join(root, VERIFIED, name)))
    except OSError:
        pass
    finally:
        os.close(vfd)
    return out


def scan_root(r, oc, at):
    """Items for one root, plus notes in plain words."""
    root = r['root']
    items, notes = [], []
    if not os.path.isdir(root):
        notes.append('the root folder does not exist, nothing to clean')
        return items, notes
    used = in_use_paths(r)
    if used is None:
        notes.append('its in-use command failed or timed out, so everything here is kept')
    notes += unverified_notes(root)
    cutoff = at - r['min_age'] * 60
    try:
        names = sorted(os.listdir(root))
    except OSError:
        notes.append('the root folder cannot be read')
        return items, notes
    for name in names:
        if name in HOLDING:
            continue  # the holding folders of a deletion are never candidates
        path = os.path.join(root, name)
        try:
            d = describe(path)
        except OSError:
            items.append(item(path, 0, 'keep', 'unreadable', 'unknown'))
            continue
        kind = 'link' if d['link'] else ('folder' if d['isdir'] else 'file')
        action, reason = decide(d, path, used, cutoff, r, oc, True)
        it = item(path, d['size'], action, reason, kind)
        it['dev'], it['ino'] = d['dev'], d['ino']
        it['git_ids'] = d.get('git_ids', {})
        if action == 'delete' and kind == 'folder' and d['files'] == 0:
            it['reason'] = 'empty folder, older than %d min' % r['min_age']
        items.append(it)
        if action == 'keep' and kind == 'folder':
            for ep, enewest in d['empties']:
                ea, er = decide({'newest': enewest, 'link': False}, ep, used, cutoff, r, oc, False)
                try:
                    est = os.lstat(ep)
                except OSError:
                    continue
                if ea == 'keep' and er.startswith('in use'):
                    continue  # under something in use: expected, not worth a line
                reason = 'empty folder, older than %d min' % r['min_age'] if ea == 'delete' else 'empty folder: ' + er
                ei = item(ep, est.st_blocks * 512, ea, reason, 'empty')
                ei['dev'], ei['ino'] = est.st_dev, est.st_ino
                items.append(ei)
    return items, notes


def collect(kit_home, only=None, upgrade=False):
    all_roots, problems = valid_roots(kit_home, upgrade=upgrade)
    roots = all_roots
    if only is not None:
        want = os.path.realpath(only)
        roots = [r for r in all_roots if r['root'] == want]
        if not roots:
            die(2, 'kit-scratch: not a registered root: %s' % only)
    oc = OpenCheck()
    at = now()
    res = []
    for r in roots:
        items, notes = scan_root(r, oc, at)
        for it in items:  # never delete something that holds another registered root
            if it['action'] == 'delete':
                for o in all_roots:
                    if o is not r and related(o['root'], it['path']):
                        it['action'], it['reason'] = 'keep', 'holds another registered root'
        res.append({'r': r, 'items': items, 'notes': notes})
    return res, problems, all_roots


def totals(items):
    dele = [i for i in items if i['action'] == 'delete']
    keep = [i for i in items if i['action'] == 'keep']
    reasons = {}
    for i in keep:
        k = i['reason'].split(': ', 1)[1] if i['kind'] == 'empty' else i['reason']
        reasons[k] = reasons.get(k, 0) + 1
    return dele, keep, reasons


def flat(res):
    return [i for x in res for i in x['items']]


def print_summary(res, verb):
    dele, keep, reasons = totals(flat(res))
    print('%s: %s in %d items; kept %s in %d items' % (
        verb, gb(sum(i['bytes'] for i in dele)), len(dele), gb(sum(i['bytes'] for i in keep)), len(keep)))
    if reasons:
        print('kept by reason: ' + ', '.join('%s: %d' % (k, v) for k, v in sorted(reasons.items())))


def cmd_scan(kit_home, args):
    opts = parse_opts(args, {'--root': 1, '--json': 0})
    res, problems, _ = collect(kit_home, opts.get('--root'))
    if '--json' in opts:
        dele, keep, reasons = totals(flat(res))
        print(json.dumps({
            'roots': [{'root': x['r']['root'], 'owner': x['r']['owner'], 'min_age_minutes': x['r']['min_age'],
                       'notes': x['notes'],
                       'items': [{'path': i['path'], 'kind': i['kind'], 'bytes': i['bytes'],
                                  'action': i['action'], 'reason': i['reason']} for i in x['items']]}
                      for x in res],
            'summary': {'deletable_bytes': sum(i['bytes'] for i in dele), 'deletable_items': len(dele),
                        'kept_bytes': sum(i['bytes'] for i in keep), 'kept_items': len(keep),
                        'kept_by_reason': reasons}}, indent=2))
        return 4 if problems else 0
    for x in res:
        r = x['r']
        print('root %s (owner %s, min age %d min)' % (esc(r['root']), esc(r['owner']), r['min_age']))
        for n in x['notes']:
            print('  note: ' + n)
        for i in x['items']:
            print('  %-6s %10s  %s  (%s)' % (i['action'], gb(i['bytes']), esc(i['path']), i['reason']))
    print_summary(res, 'scan (dry run, nothing deleted): deletable')
    return 4 if problems else 0


# ---- deleting ----------------------------------------------------------------------------------

def log_path():
    return os.path.join(home(), '.local', 'state', 'kit-scratch', 'log')


def log_line(owner, path, nbytes, reason):
    p = log_path()
    os.makedirs(os.path.dirname(p), exist_ok=True)
    line = '%s\t%s\t%s\t%d\t%s\n' % (datetime.datetime.fromtimestamp(now()).strftime('%Y-%m-%dT%H:%M:%S'),
                                     esc(owner), esc(path), nbytes, esc(reason))
    fd = os.open(p, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, line.encode('utf-8', 'surrogateescape'))
    finally:
        os.close(fd)


def git_common_of(wt):
    """For a folder holding a .git FILE that points into a repo's worktrees folder: that repo's git dir."""
    gf = os.path.join(wt, '.git')
    try:
        if os.path.islink(gf) or not os.path.isfile(gf):
            return None
        with open(gf, 'r', errors='replace') as f:
            first = f.readline().strip()
    except OSError:
        return None
    if not first.startswith('gitdir:'):
        return None
    gd = first[len('gitdir:'):].strip()
    if not os.path.isabs(gd):
        gd = os.path.join(wt, gd)
    gd = os.path.realpath(gd)
    if os.path.basename(os.path.dirname(gd)) != 'worktrees':
        return None
    common = os.path.dirname(os.path.dirname(gd))
    return common if os.path.isdir(common) else None


def git(common, args):
    where = ('-C', os.path.dirname(common)) if os.path.basename(common) == '.git' else ('--git-dir', common)
    return safe_git(where, args, GIT_TIMEOUT)


def worktree_state(common, wt):
    """None when git does not list wt as a worktree of that repository (or cannot be asked), 'locked' when it is
    listed and somebody locked it, else 'ok'."""
    code, out = git(common, ['worktree', 'list', '--porcelain'])
    if code != 0:
        return None
    want = os.path.realpath(wt)
    for block in out.split('\n\n'):
        lines = block.strip('\n').split('\n')
        if lines[0].startswith('worktree ') and os.path.realpath(lines[0][len('worktree '):]) == want:
            return 'locked' if any(l == 'locked' or l.startswith('locked ') for l in lines[1:]) else 'ok'
    return None


def open_dir_nofollow(path):
    """An open descriptor of a folder given by its resolved absolute path, opened one component at a time from
    / with no link followed at any step."""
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


def open_verified_root(r):
    """The one way a registry entry becomes a folder to work in: an open descriptor of the root, reached
    without following any link and checked to be the folder that was registered. (fd, '') or (None, why).
    Creating in the kit folder, cleaning and clean --item all work through this descriptor, not the path."""
    try:
        fd = open_dir_nofollow(r['root'])
    except OSError:
        return None, 'the root cannot be opened without following a link'
    why, _ = identity_problem(r['entry'], os.fstat(fd))
    if why:
        os.close(fd)
        return None, why
    return fd, ''


class Crossing(Exception):
    """Deleting reached a folder on another filesystem (a mount point). Nothing in it was touched."""

    def __init__(self, where):
        Exception.__init__(self, where)
        self.where = where


def dev_of(st, name):
    """The device of a stat result. Test hook (test mode only): KIT_SCRATCH_MOUNT_NAME names a folder that is
    treated as lying on another filesystem."""
    if name and name == hook('KIT_SCRATCH_MOUNT_NAME'):
        return st.st_dev + 1
    return st.st_dev


def make_writable(fd):
    """Give the owner full access to the open folder fd, through that descriptor and nothing else: never by a
    path, so a folder swapped for a link in the meantime is never the one that changes. A folder whose mode
    cannot be changed this way (or that could not be opened at all) is not changed: the caller's delete fails
    and the item is kept with that reason."""
    st = os.fstat(fd)
    if stat.S_ISDIR(st.st_mode) and st.st_uid == os.getuid() and (st.st_mode & 0o700) != 0o700:
        os.fchmod(fd, stat.S_IMODE(st.st_mode) | 0o700)


def delete_tree(parent_fd, name, top_dev=None, trail=''):
    """Delete a folder below an open descriptor (as lib/retained.py does). Links are removed, never followed. A
    folder on another device than the item's top folder is a mount point: Crossing is raised before it is
    entered (what was removed before stays removed)."""
    fd = os.open(name, NOFOLLOW_DIR, dir_fd=parent_fd)
    try:
        if top_dev is None:
            top_dev = os.fstat(fd).st_dev
        make_writable(fd)
        for entry in os.listdir(fd):
            est = os.lstat(entry, dir_fd=fd)
            if stat.S_ISDIR(est.st_mode):
                if dev_of(est, entry) != top_dev:
                    raise Crossing(trail + entry)
                delete_tree(fd, entry, top_dev, trail + entry + '/')
            else:
                os.unlink(entry, dir_fd=fd)
    finally:
        os.close(fd)
    os.rmdir(name, dir_fd=parent_fd)


def only_folders(parent_fd, name):
    """True when name (a folder below an open descriptor) holds nothing but folders, all the way down."""
    try:
        fd = os.open(name, NOFOLLOW_DIR, dir_fd=parent_fd)
    except OSError:
        return False
    try:
        for entry in os.listdir(fd):
            if not stat.S_ISDIR(os.lstat(entry, dir_fd=fd).st_mode) or not only_folders(fd, entry):
                return False
        return True
    except OSError:
        return False
    finally:
        os.close(fd)


def open_hold(root_fd, create):
    """The holding folder of a root, locked so two cleans never work in it at once. (fd, '') or (None, why)."""
    try:
        if create:
            try:
                os.mkdir(HOLD, 0o700, dir_fd=root_fd)
            except FileExistsError:
                pass
        fd = os.open(HOLD, NOFOLLOW_DIR, dir_fd=root_fd)
    except OSError as e:
        return None, 'the holding folder %s cannot be used: %s' % (HOLD, e.strerror or e)
    try:
        st = os.fstat(fd)
        if st.st_uid != os.getuid():
            raise OSError('not yours')
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return None, 'another clean is working in this root, or the holding folder %s is not yours' % HOLD
    return fd, ''


def open_verified(root_fd, create):
    """The folder of items whose identity was checked, private to the owner. (fd, '') or (None, why). An entry
    in it is deleted only when its record shows that this tool put it there (see verified_state)."""
    try:
        if create:
            try:
                os.mkdir(VERIFIED, 0o700, dir_fd=root_fd)
            except FileExistsError:
                pass
        fd = os.open(VERIFIED, NOFOLLOW_DIR, dir_fd=root_fd)
    except OSError as e:
        return None, 'the folder %s cannot be used: %s' % (VERIFIED, e.strerror or e)
    if os.fstat(fd).st_uid != os.getuid():
        os.close(fd)
        return None, 'the folder %s is not yours' % VERIFIED
    return fd, ''


RECORD = '.record'
HELD_NAME = re.compile(r'^[0-9]+\.[0-9]+$')  # the names this tool gives what it takes out: pid.counter


def write_record(verified_fd, held, st):
    """The proof that this tool verified an item: its identity and the time, in a file next to it. Written before
    the item arrives, so an item in the folder never lacks one."""
    dev, ino, birth = identity_st(st)
    rec = {'dev': dev, 'ino': ino, 'time': now()}
    if birth is not None:
        rec['birth'] = birth
    fd = os.open(held + RECORD, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, 'O_NOFOLLOW', 0), 0o600,
                 dir_fd=verified_fd)
    try:
        os.write(fd, json.dumps(rec).encode('utf-8'))
    finally:
        os.close(fd)


def read_record(verified_fd, held):
    """The record of an item, or None when it is missing, not a plain file of ours, or not a record."""
    try:
        st = os.lstat(held + RECORD, dir_fd=verified_fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > 4096:
            return None
        fd = os.open(held + RECORD, os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0), dir_fd=verified_fd)
        try:
            rec = json.loads(os.read(fd, 4096).decode('utf-8'))
        finally:
            os.close(fd)
    except (OSError, ValueError):
        return None
    return rec if isinstance(rec, dict) and is_int(rec.get('ino')) else None


def record_fits(rec, st):
    """The item that is there is the one the record describes: same inode and creation time where the platform
    has one (the device number of a disk changes between restarts), else device and inode."""
    dev, ino, birth = identity_st(st)
    if ino != rec['ino']:
        return False
    if birth is not None and is_int(rec.get('birth')):
        return birth == rec['birth']
    return is_int(rec.get('dev')) and dev == rec['dev']


def verified_state(verified_fd):
    """[(name, state)] for every entry of the verified folder. 'proven': named the way this tool names what it
    takes out, with a record that fits it. 'unproven': anything else (put there by hand, left by an older version,
    or replaced since). 'orphan': a record whose item is gone. Looks only."""
    names = sorted(os.listdir(verified_fd))
    out = []
    for name in names:
        if name.endswith(RECORD) and HELD_NAME.match(name[:-len(RECORD)]):
            if name[:-len(RECORD)] not in names:
                out.append((name, 'orphan'))
            continue
        rec = read_record(verified_fd, name) if HELD_NAME.match(name) else None
        try:
            fits = rec is not None and record_fits(rec, os.lstat(name, dir_fd=verified_fd))
        except OSError:
            fits = False
        out.append((name, 'proven' if fits else 'unproven'))
    return out


def sweep_verified(r, verified_fd):
    """Delete what an earlier, interrupted run left among the verified items, but only entries whose record shows
    this tool verified them. Anything else in the folder is kept (scan and report name it); what an interrupted
    run left in the other holding folder was never verified and is not touched here either."""
    for name, state in verified_state(verified_fd):
        try:
            if state == 'orphan':
                os.unlink(name, dir_fd=verified_fd)
            elif state == 'proven':
                if stat.S_ISDIR(os.lstat(name, dir_fd=verified_fd).st_mode):
                    delete_tree(verified_fd, name)
                else:
                    os.unlink(name, dir_fd=verified_fd)
                os.unlink(name + RECORD, dir_fd=verified_fd)
                log_line(r['owner'], os.path.join(r['root'], VERIFIED, name), 0, 'leftover of an interrupted clean')
        except Crossing as c:
            sys.stderr.write('kit-scratch: kept the leftover %s/%s: a folder in it (%s) is another filesystem\n'
                             % (VERIFIED, esc(name), esc(c.where)))
        except OSError as e:
            sys.stderr.write('kit-scratch: could not delete the leftover %s/%s: %s\n' % (VERIFIED, esc(name), e))


def contained(path, roots):
    """(root, real path) when the real location of path (its parent resolved, its own name never followed) is
    strictly inside a registered root, else None."""
    parent, name = os.path.split(path)
    if not name or name in ('.', '..'):
        return None
    real = os.path.join(os.path.realpath(parent), name)
    for r in roots:
        if inside(real, r['root']):
            return r, real
    return None


def before_move(path):
    """Nothing. The moment between the checks and the move, named so a test can act in it."""


def after_move(path):
    """Nothing. The moment after the item was taken out and before its identity is checked."""


def before_git(path):
    """Nothing. The moment between finding a registered worktree inside a candidate and taking it aside."""


def after_verified(path):
    """Nothing. The moment after the item was moved on to the verified folder and before it is deleted."""


_held = [0]


def put_back(parent_fd, name, hold_fd, held, folder=HOLD):
    """Something other than the checked item was taken: return it where it was, or beside it."""
    for target in (name, 'kept-%d-%d' % (os.getpid(), _held[0])):
        try:
            os.lstat(target, dir_fd=parent_fd)
        except FileNotFoundError:
            try:
                os.rename(held, target, src_dir_fd=hold_fd, dst_dir_fd=parent_fd)
                return
            except OSError:
                pass
    sys.stderr.write('kit-scratch: could not put back %s; it is in %s\n' % (esc(held), folder))


def gone(fd, name):
    try:
        os.lstat(name, dir_fd=fd)
        return False
    except FileNotFoundError:
        return True


def take_out_and_delete(parent_fd, name, scanned, kind, hold_fd, verified_fd, before, after, label):
    """The bound deletion of one folder, file or link below an open descriptor: it must still be what was
    scanned (inode), is moved into the holding folder, looked at again, given its record and moved on to the
    verified folder only if it is still the checked one, and only then deleted, by descriptor. Returns (ok, why
    not). An item that was taken out and is then not shown to be the checked one is put back, or stays in the
    holding folder, which no clean ever empties."""
    try:
        st = os.lstat(name, dir_fd=parent_fd)
    except OSError:
        return False, 'gone'
    if (st.st_dev, st.st_ino) != tuple(scanned):
        return False, 'changed since the scan'
    isdir = stat.S_ISDIR(st.st_mode)
    before(label)
    _held[0] += 1
    held = '%d.%d' % (os.getpid(), _held[0])
    try:
        os.rename(name, held, src_dir_fd=parent_fd, dst_dir_fd=hold_fd)
    except OSError as e:
        return False, 'could not move it aside: %s' % (e.strerror or e)
    after(label)
    got = os.lstat(held, dir_fd=hold_fd)
    if (got.st_dev, got.st_ino) != (st.st_dev, st.st_ino):
        put_back(parent_fd, name, hold_fd, held)
        return False, 'changed while it was being deleted'
    if isdir and kind == 'empty' and not only_folders(hold_fd, held):
        # only folders may go; a file or link that appeared since the scan stops it
        put_back(parent_fd, name, hold_fd, held)
        return False, 'not empty any more'
    # it is the checked item: only now does it get its record and move on to where any clean may delete it
    try:
        write_record(verified_fd, held, got)
        os.rename(held, held, src_dir_fd=hold_fd, dst_dir_fd=verified_fd)
    except OSError as e:
        if not gone(hold_fd, held):
            sys.stderr.write('kit-scratch: could not move %s on; it is in %s\n' % (esc(held), HOLD))
        if gone(verified_fd, held):
            try:
                os.unlink(held + RECORD, dir_fd=verified_fd)
            except OSError:
                pass
        return False, 'could not move it on after checking it: %s' % (e.strerror or e)
    after_verified(label)
    try:
        if not isdir:
            os.unlink(held, dir_fd=verified_fd)  # a file, or a link: removed, never followed
        else:
            delete_tree(verified_fd, held)
    except (Crossing, OSError) as e:
        # not deleted (some of it may be): back where it was, so it is a candidate like any other next time
        put_back(parent_fd, name, verified_fd, held, VERIFIED)
        if gone(verified_fd, held):
            try:
                os.unlink(held + RECORD, dir_fd=verified_fd)
            except OSError:
                pass
        if isinstance(e, Crossing):
            return False, ('a folder inside it (%s) is another filesystem and was not entered; what was already '
                           'removed stays removed' % esc(e.where))
        return False, 'delete failed: %s' % (e.strerror or e)
    try:
        os.unlink(held + RECORD, dir_fd=verified_fd)
    except OSError:
        pass
    return True, ''


def nested_worktrees(real):
    """Folders at or below real that hold a .git file (never looking inside .git folders or following links)."""
    nested = []
    for dirpath, dirnames, filenames in os.walk(real, followlinks=False):
        if '.git' in filenames:
            nested.append(dirpath)
        dirnames[:] = [d for d in dirnames if d != '.git' and not os.path.islink(os.path.join(dirpath, d))]
    return sorted(nested, key=len, reverse=True)


def remove_nested(parent_fd, name, real, wt, it, hold_fd, verified_fd):
    """Take one registered worktree inside a candidate out of it, bound the same way as any item: reached from the
    candidate's descriptor without following a link, it must still be the folder the scan saw."""
    scanned = (it.get('git_ids') or {}).get(wt)
    if scanned is None:
        return False, 'changed since the scan'  # not seen by the scan: it appeared since
    comps = [c for c in os.path.relpath(wt, real).split(os.sep) if c != '.']
    fd = os.open(name, NOFOLLOW_DIR, dir_fd=parent_fd)
    try:
        st = os.fstat(fd)
        if (st.st_dev, st.st_ino) != (it.get('dev'), it.get('ino')):
            return False, 'changed since the scan'
        for comp in comps[:-1]:
            nfd = os.open(comp, NOFOLLOW_DIR, dir_fd=fd)
            os.close(fd)
            fd = nfd
        return take_out_and_delete(fd, comps[-1], scanned, 'folder', hold_fd, verified_fd, before_git, after_move, wt)
    except OSError:
        return False, 'changed since the scan'
    finally:
        os.close(fd)


def take_worktrees(parent_fd, name, real, it, r, prune, hold_fd, verified_fd):
    """Before a candidate goes, every registered worktree in it: kept when locked or holding unpushed work,
    otherwise taken out through the bound deletion (no `git worktree remove`: git works by path, and what sits at
    a path can change). The repository learns about it from `git worktree prune`, which the caller runs, since git
    forgets worktrees whose folder is gone. (ok, why not)."""
    for wt in nested_worktrees(real):
        common = git_common_of(wt)
        state = worktree_state(common, wt) if common else None
        if state is None:
            continue
        rel = esc(os.path.relpath(wt, real))
        if state == 'locked':
            return False, 'git worktree is locked: %s' % rel
        if r.get('nested_git') != 'discard' and unpushed_work(wt):
            return False, 'unpushed git work in %s' % rel
        prune.add(common)
        if wt == real:
            continue  # the candidate itself: the bound deletion of the item takes it
        ok, why = remove_nested(parent_fd, name, real, wt, it, hold_fd, verified_fd)
        if not ok:
            return False, '%s: %s' % (why, rel)
    return True, ''


def apply_one(it, r, all_roots, prune_repos, root_fd, hold_fd, verified_fd):
    """Delete one planned item. Returns (ok, why not). The item is looked at relative to the pinned root
    descriptor, asked about once more (any file open below it keeps it), and then taken out by
    take_out_and_delete, never by a path that something could have been swapped under. Registered git worktrees
    inside a candidate are taken out the same way, one by one, before it."""
    hit = contained(it['path'], all_roots)
    if not hit or hit[0]['root'] != r['root']:
        return False, 'outside its root'
    real = hit[1]
    rel = os.path.relpath(real, r['root']).split(os.sep)
    parent_fd = os.dup(root_fd)
    try:
        for comp in rel[:-1]:
            nfd = os.open(comp, NOFOLLOW_DIR, dir_fd=parent_fd)
            os.close(parent_fd)
            parent_fd = nfd
        name = rel[-1]
        try:
            st = os.lstat(name, dir_fd=parent_fd)
        except OSError:
            return False, 'gone'
        scanned = (it.get('dev'), it.get('ino'))
        if (st.st_dev, st.st_ino) != scanned:
            return False, 'changed since the scan'
        ok, why = check_below(it, real)
        if not ok:
            return False, why
        if stat.S_ISDIR(st.st_mode) and it['kind'] != 'empty':
            ok, why = take_worktrees(parent_fd, name, real, it, r, prune_repos, hold_fd, verified_fd)
            if not ok:
                return False, why
        return take_out_and_delete(parent_fd, name, scanned, it['kind'], hold_fd, verified_fd,
                                   before_move, after_move, real)
    except OSError as e:
        return False, 'changed since the scan (%s)' % (e.strerror or e)
    finally:
        os.close(parent_fd)


def apply_items(r, todo, all_roots, prune):
    """[(item, ok, why not)] for the items to delete in one root, worked through its verified descriptor."""
    root_fd, why = open_verified_root(r)
    if root_fd is None:
        return [(it, False, why) for it in todo]
    try:
        hold_fd, why = open_hold(root_fd, True)
        if hold_fd is None:
            return [(it, False, why) for it in todo]
        try:
            verified_fd, why = open_verified(root_fd, True)
            if verified_fd is None:
                return [(it, False, why) for it in todo]
            try:
                sweep_verified(r, verified_fd)
                return [(it,) + apply_one(it, r, all_roots, prune, root_fd, hold_fd, verified_fd) for it in todo]
            finally:
                os.close(verified_fd)
        finally:
            os.close(hold_fd)
    finally:
        os.close(root_fd)


def refuse_foreign_home():
    """Deleting commands run only in the owner's real environment. A HOME that is not the account home means a
    test, sandbox or wrapper environment: in-use commands there can print paths for a different home and match
    nothing (2026-11-25: a test run deleted in-use copies that way). Refuse instead of guessing."""
    if os.environ.get('HOME') and os.path.realpath(os.environ['HOME']) != home():
        die(2, 'kit-scratch: HOME is not the account home; refusing to delete in this environment')

def cmd_clean(kit_home, args):
    if '--apply' in args:
        refuse_foreign_home()
    opts = parse_opts(args, {'--root': 1, '--apply': 0, '--item': 1})
    if '--item' in opts:
        if '--root' in opts:
            die(2, 'kit-scratch: --item and --root cannot be used together')
        return clean_item(kit_home, opts['--item'], '--apply' in opts)
    res, problems, all_roots = collect(kit_home, opts.get('--root'), upgrade='--apply' in opts)
    if '--apply' not in opts:
        for x in res:
            for n in x['notes']:
                print('note: %s: %s' % (esc(x['r']['root']), n))
        print_summary(res, 'dry run (add --apply to delete): deletable')
        return 4 if problems else 0
    freed, failed = 0, 0
    prune = set()
    for x in res:
        todo = [it for it in x['items'] if it['action'] == 'delete']
        if not todo:
            continue
        for it, ok, why in apply_items(x['r'], todo, all_roots, prune):
            if ok:
                freed += it['bytes']
                log_line(x['r']['owner'], it['path'], it['bytes'], it['reason'])
            else:
                failed += 1
                it['action'], it['reason'] = 'keep', 'could not delete: ' + why
                log_line(x['r']['owner'], it['path'], 0, 'NOT DELETED: ' + why)
                sys.stderr.write('kit-scratch: not deleted: %s (%s)\n' % (esc(it['path']), why))
    for common in prune:
        git(common, ['worktree', 'prune'])
    _, keep, reasons = totals(flat(res))
    print('kit-scratch: freed %s; kept %d items' % (gb(freed), len(keep)))
    if reasons:
        print('kept by reason: ' + ', '.join('%s: %d' % (k, v) for k, v in sorted(reasons.items())))
    return 4 if (failed or problems) else 0


# ---- the kit's folder for throwaway clones ------------------------------------------------------

KIT_OWNER = 'kit-disposable'
KIT_MIN_AGE = 1440


def kit_dir():
    """Where throwaway clones go: the same place for everyone, under the account's home (never $HOME)."""
    return os.path.join(home(), '.cache', 'routing-kit', 'scratch')


def cmd_dir(kit_home, args):
    if args:
        usage()
    print(kit_dir())
    return 0


def slugify(name):
    s = re.sub(r'[^a-z0-9-]+', '-', name.lower()).strip('-')[:40].strip('-')
    return s or 'x'


KIT_PARTS = ('.cache', 'routing-kit', 'scratch')


def open_kit_folder():
    """The kit folder as an open descriptor, made if it is missing. Every component below the account home is
    opened with no link followed (a link anywhere is refused) and created with mode 700 when absent, so the
    folder that is checked, registered and written into is the one at the fixed place and no other."""
    try:
        fd = open_dir_nofollow(home())
    except OSError as e:
        die(2, 'kit-scratch: cannot open the home folder: %s' % (e.strerror or e))
    try:
        for part in KIT_PARTS:
            try:
                nfd = os.open(part, NOFOLLOW_DIR, dir_fd=fd)
            except FileNotFoundError:
                os.mkdir(part, 0o700, dir_fd=fd)
                nfd = os.open(part, NOFOLLOW_DIR, dir_fd=fd)
            os.close(fd)
            fd = nfd
        st = os.fstat(fd)
        if st.st_uid != os.getuid():
            die(2, 'kit-scratch: %s is not a folder of yours; nothing was changed' % kit_dir())
        return fd
    except OSError as e:
        os.close(fd)
        die(2, 'kit-scratch: cannot use %s (a link, or not a folder?): %s; nothing was changed'
            % (kit_dir(), e.strerror or e))
    except BaseException:
        os.close(fd)
        raise


def refuse_owner_entry(entries, root, st):
    """An entry for the kit folder that is not marked as the kit's was made by the owner with his own settings.
    `new` is open to agents, so it must never replace it. The folder is recognised by what it is, not by its
    spelling: on a case-insensitive disk .../Scratch and .../scratch are one folder."""
    for e in entries:
        er = e.get('root') if isinstance(e, dict) else None
        if not isinstance(er, str):
            continue
        same = er == root
        if not same and st is not None and os.path.isabs(er):
            try:
                other = os.stat(er)
                same = (other.st_dev, other.st_ino) == (st.st_dev, st.st_ino)
            except OSError:
                pass
        if same and not (er == root and e.get('kit') is True):
            die(2, 'kit-scratch: %s is registered by its owner with other settings; unregister it '
                   '(kit-scratch unregister --root %s) to let the kit manage it; nothing was made'
                % (root, shlex.quote(er)))


def ensure_kit_registered(kit_home, entries, root, st):
    """Register the kit's own root (the caller holds the registry lock). A missing entry, or a kit entry whose
    folder is no longer the one registered (removed and made again), gets a fresh entry."""
    for e in entries:
        if isinstance(e, dict) and e.get('root') == root and e.get('kit') is True:
            if identity_problem(e, st)[0] is None:
                return
    rest = [e for e in entries if not (isinstance(e, dict) and e.get('root') == root)]
    clash = nested_conflict(rest, root)
    if clash:
        die(2, 'kit-scratch: refused: ' + clash)
    entry = make_entry(root, st, KIT_OWNER, KIT_MIN_AGE, 'discard')
    entry['kit'] = True
    rest.append(entry)
    save_registry(kit_home, rest)


def cmd_new(kit_home, args):
    if len(args) != 1:
        usage()
    root = kit_dir()
    why = refuse_reason(root)
    if why:
        die(2, 'kit-scratch: refused: %s is not allowed as a scratch root: %s' % (root, why))
    day = datetime.datetime.fromtimestamp(now()).strftime('%Y-%m-%d')
    alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789'
    with registry_lock(kit_home):  # the owner check and the write below are one step
        refuse_owner_entry(load_registry(kit_home), root, None)  # a missing folder cannot be another spelling
        fd = open_kit_folder()
        try:
            st = os.fstat(fd)
            entries = load_registry(kit_home)
            refuse_owner_entry(entries, root, st)
            if (st.st_mode & 0o777) != 0o700:
                os.fchmod(fd, 0o700)
                st = os.fstat(fd)
            ensure_kit_registered(kit_home, entries, root, st)
            for _ in range(20):
                name = '%s-%s-%s' % (day, slugify(args[0]), ''.join(secrets.choice(alphabet) for _ in range(6)))
                try:
                    os.mkdir(name, 0o700, dir_fd=fd)  # atomic; a clash just draws new characters
                except FileExistsError:
                    continue
                except OSError as e:
                    die(2, 'kit-scratch: cannot make a folder in %s: %s' % (root, e.strerror or e))
                print(os.path.join(root, name))
                return 0
        finally:
            os.close(fd)
    die(2, 'kit-scratch: could not find a free name in %s' % root)


def clean_item(kit_home, raw, apply):
    """Delete one direct child of the kit folder now, whatever its age. Every other check of decide() applies."""
    if not os.path.isabs(raw):
        die(2, 'kit-scratch: --item must be an absolute path')
    if apply:
        refuse_foreign_home()
    path = raw.rstrip('/')
    parent, name = os.path.split(path)
    if not name or name in ('.', '..'):
        die(2, 'kit-scratch: not an item of the disposable folder: %s' % esc(raw))
    kroot = os.path.realpath(kit_dir())
    real = os.path.join(os.path.realpath(parent), name)
    if os.path.dirname(real) != kroot:
        die(2, 'kit-scratch: not an item of the disposable folder (%s): %s' % (kit_dir(), esc(raw)))
    roots, _ = valid_roots(kit_home, only=kroot, upgrade=apply)
    kit = [r for r in roots if r['root'] == kroot and r['kit']]
    if not kit:
        die(2, 'kit-scratch: the disposable folder is not registered or not valid; nothing was deleted')
    r = kit[0]
    try:
        d = describe(real)
    except OSError:
        die(2, 'kit-scratch: no such item: %s' % esc(raw))
    kind = 'link' if d['link'] else ('folder' if d['isdir'] else 'file')
    action, reason = 'keep', 'holds another registered root'
    others = [e.get('root') for e in load_registry(kit_home)
              if isinstance(e, dict) and isinstance(e.get('root'), str) and e['root'] != kroot]
    if not any(related(os.path.realpath(o), real) for o in others):
        action, reason = decide(d, real, in_use_paths(r), float('inf'), r, OpenCheck(deep=True), True)
        if action == 'delete':
            reason = 'deleted on request (clean --item), not in use'
    it = item(real, d['size'], action, reason, kind)
    it['dev'], it['ino'] = d['dev'], d['ino']
    it['git_ids'] = d.get('git_ids', {})
    it['deep'] = True  # the one item somebody asked for: the longer time limit for the open-file check
    if not apply:
        print('dry run (add --apply to delete): would %s %s %s (%s)' % (
            'delete' if action == 'delete' else 'keep', kind, esc(real), reason))
        return 0
    if action != 'delete':
        sys.stderr.write('kit-scratch: kept: %s (%s)\n' % (esc(real), reason))
        log_line(r['owner'], real, 0, 'NOT DELETED: ' + reason)
        return 4
    prune = set()
    _, ok, why = apply_items(r, [it], roots, prune)[0]
    for common in prune:
        git(common, ['worktree', 'prune'])
    if not ok:
        sys.stderr.write('kit-scratch: not deleted: %s (%s)\n' % (esc(real), why))
        log_line(r['owner'], real, 0, 'NOT DELETED: ' + why)
        return 4
    log_line(r['owner'], real, d['size'], reason)
    print('kit-scratch: freed %s (%s)' % (gb(d['size']), esc(real)))
    return 0


def cmd_report(kit_home, args):
    if args:
        usage()
    res, problems, _ = collect(kit_home)
    if not res:
        print('kit-scratch: 0 registered roots')
        return 4 if problems else 0
    left = []
    for x in res:
        r = x['r']
        dele, keep, _ = totals(x['items'])
        print('%s (owner %s): deletable %s in %d items, kept %s in %d items' % (
            esc(r['root']), esc(r['owner']), gb(sum(i['bytes'] for i in dele)), len(dele),
            gb(sum(i['bytes'] for i in keep)), len(keep)))
        print('  clean it: kit-scratch clean --root %s --apply' % shlex.quote(r['root']))
        for n in x['notes']:
            left.append('%s: %s' % (esc(r['root']), n))
        for i in keep:
            if i['kind'] == 'empty':
                left.append('%s is an empty folder that was kept (%s)' % (esc(i['path']), i['reason'].split(': ', 1)[1]))
            elif i['reason'] == 'open-check unknown':
                left.append('%s was kept because the tool could not tell whether a process uses it' % esc(i['path']))
    print('all roots: kit-scratch clean --apply')
    if left:
        print('Left behind that this tool did not remove:')
        for l in left:
            print('  ' + l)
    return 4 if problems else 0


# ---- free space --------------------------------------------------------------------------------

def free_gb():
    cmd = hook('KIT_SCRATCH_DF_CMD')
    if cmd:  # test mode only; run as argv, never through a shell
        try:
            _, out = run(shlex.split(cmd), 30)
            return float(out.strip().split()[0])
        except (ValueError, IndexError):
            die(2, 'kit-scratch: KIT_SCRATCH_DF_CMD did not print a number of GB')
    return shutil.disk_usage(home()).free / GB


def cmd_free_check(kit_home, args):
    refuse_foreign_home()
    opts = parse_opts(args, {'--min-gb': 1})
    if '--min-gb' not in opts:
        usage()
    try:
        need = float(opts['--min-gb'])
    except ValueError:
        usage()
    if need < 0:
        usage()
    have = free_gb()
    if have >= need:
        print('kit-scratch: %.1f GB free (need %g)' % (have, need))
        return 0
    cmd_clean(kit_home, ['--apply'])
    have = free_gb()
    if have >= need:
        print('kit-scratch: %.1f GB free after cleaning (need %g)' % (have, need))
        return 0
    res, _, _ = collect(kit_home)
    held = sum(i['bytes'] for i in flat(res) if i['action'] == 'keep' and i['kind'] != 'empty')
    print('disk low: %.1f GB free, need %g, %.1f GB still held by in-use items' % (have, need, held / GB))
    return 3


def main(argv):
    if len(argv) < 3:
        usage()
    kit_home, cmd, args = argv[1], argv[2], argv[3:]
    table = {'register': cmd_register, 'unregister': cmd_unregister, 'roots': cmd_roots, 'scan': cmd_scan,
             'clean': cmd_clean, 'report': cmd_report, 'free-check': cmd_free_check,
             'dir': cmd_dir, 'new': cmd_new}
    if cmd not in table:
        usage()
    return table[cmd](kit_home, args)


if __name__ == '__main__':
    sys.exit(main(sys.argv))
