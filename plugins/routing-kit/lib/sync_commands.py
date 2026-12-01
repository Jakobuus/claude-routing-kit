#!/usr/bin/env python3
"""kit-sync commands implementation (invoked via kit_python3).

Writes one small wrapper per kit command into a folder on PATH, so the names the kit's rules use work
when the kit is installed by syncing hooks (nothing then puts bin/ on PATH). A symlink would not do: the
scripts find their folder with dirname "$0".

Commands are the executable regular files directly in the kit's bin/, except kit-common (a library that is
only sourced) and hidden files.

A wrapper file is the kit's own when it carries MARKER, or when it is one of the old hand-made wrappers
(a short script whose only command is an exec of a same-named file in a plugins/routing-kit/bin folder).
Anything else with that name, and every symlink, is left alone. All file work goes through an open handle
on the target folder and never follows links (like lib/retained.py).

Replacing or removing a wrapper acts on the very file that was checked: the entry is first moved aside
to a private name in the same folder, ".NAME.aside.PID.RANDOM" (for example ".kit-quota.aside.4242.9f3a1c"),
the moved file is checked, and only then is the new wrapper published with a no-replace link (replace) or
the moved file removed (undo). A file that is not the kit's is moved back with a no-replace link, so
nothing foreign is ever overwritten. A crash in between leaves the old wrapper, the new one, or the old
one under that private name with nothing at the real name; the next run removes such leftovers when they
are the kit's own wrappers and leaves any other file alone.
"""

import os
import re
import shlex
import stat
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sync_lock  # noqa: E402

USAGE = ("usage: kit-sync commands [--dir DIR] [--dry-run] [--undo]\n"
         "  one wrapper per kit command (every executable in the kit's bin/ except kit-common, which is\n"
         "  only sourced, and hidden files) in DIR, or in ~/.claude/bin or ~/.local/bin when on PATH")
MARKER = "routing-kit wrapper (kit-sync commands)"
MAX_WRAPPER_BYTES = 4096
HOME_FOR_CHECKS = [None]  # the home that `$HOME` in an old wrapper means; set in main()
# kit-common is sourced by the other scripts; running it does nothing, so it gets no wrapper.
NOT_COMMANDS = ("kit-common",)
ASIDE_RE = re.compile(r"^\.(.+)\.aside\.\d+\.[0-9a-f]+$")
HOOK = [None]  # tests only: called as HOOK[0](stage, name) at the moments where a race could happen


def parse_args(argv):
    opts = {"dir": None, "dry_run": False, "undo": False}
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("-h", "--help"):
            print(USAGE)
            sys.exit(0)
        elif arg == "--dry-run":
            opts["dry_run"] = True
        elif arg == "--undo":
            opts["undo"] = True
        elif arg == "--dir" and i + 1 < len(argv):
            opts["dir"] = argv[i + 1]
            i += 1
        else:
            print(USAGE, file=sys.stderr)
            sys.exit(2)
        i += 1
    return opts


class Refused(Exception):
    """A plain refusal that is a usage problem (exit 2)."""


def open_folder(folder):
    """Open FOLDER without following a link in its last part. The caller's path is resolved once
    (links in the folders above it are followed); everything after goes through the descriptor."""
    abs_path = os.path.abspath(os.path.expanduser(folder))
    final = os.path.join(os.path.realpath(os.path.dirname(abs_path)), os.path.basename(abs_path))
    if os.path.islink(final):
        raise Refused("%s is a symlink; name the real folder with --dir" % folder)
    try:
        return os.open(final, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
    except OSError as exc:
        raise Refused("cannot open %s without following links: %s" % (folder, exc.strerror))


def kit_commands(bin_dir):
    """Names of the executable regular files directly in the kit's bin folder."""
    names = []
    for name in sorted(os.listdir(bin_dir)):
        if name.startswith(".") or name in NOT_COMMANDS:
            continue
        try:
            st = os.lstat(os.path.join(bin_dir, name))
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode) and st.st_mode & 0o111:
            names.append(name)
    return names


def path_dirs():
    return [d for d in os.environ.get("PATH", "").split(os.pathsep) if d]


def choose_target(opts, home):
    """(folder, message): the folder to write into, or None with a line saying why."""
    if opts["dir"]:
        folder = os.path.abspath(os.path.expanduser(opts["dir"]))
        if not os.path.isdir(folder):
            raise ValueError("--dir %s is not an existing folder" % folder)
        return folder, None
    on_path = set(os.path.realpath(d) for d in path_dirs())
    for cand in (os.path.join(home, ".claude", "bin"), os.path.join(home, ".local", "bin")):
        if os.path.isdir(cand) and os.path.realpath(cand) in on_path:
            return os.path.realpath(cand), None
    return None, "no folder on PATH was found (looked for ~/.claude/bin and ~/.local/bin); pass --dir FOLDER to choose one"


def resolves_to_kit(name, kit_bin):
    """True when `name` already resolves on PATH to the kit's own bin folder (the plugin case)."""
    for d in path_dirs():
        p = os.path.join(d, name)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return os.path.realpath(d) == os.path.realpath(kit_bin)
    return False


def wrapper_text(name, kit_bin):
    return "#!/bin/bash\n# %s: %s\nexec %s \"$@\"\n" % (
        name, MARKER, shlex.quote(os.path.join(kit_bin, name)))


def read_small(dir_fd, name):
    """(kind, text): kind is 'missing', 'link', 'other' (not a small regular file) or 'file'."""
    try:
        st = os.lstat(name, dir_fd=dir_fd)
    except FileNotFoundError:
        return "missing", ""
    if stat.S_ISLNK(st.st_mode):
        return "link", ""
    if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_WRAPPER_BYTES:
        return "other", ""
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    except OSError:
        return "other", ""
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return "other", ""
        data = os.read(fd, MAX_WRAPPER_BYTES + 1)
    finally:
        os.close(fd)
    return "file", data.decode("utf-8", "replace")


def exec_target(text, home):
    """The path a one-command `exec PATH "$@"` script runs, or None when it is anything else."""
    body = [l.strip() for l in text.splitlines() if l.strip() and not l.lstrip().startswith("#")]
    if len(body) != 1:
        return None
    try:
        words = shlex.split(body[0])
    except ValueError:
        return None
    if not words or words[0] != "exec" or len(words) not in (2, 3):
        return None
    if len(words) == 3 and words[2] != "$@":
        return None
    path = words[1]
    for var in ("${HOME}", "$HOME"):
        if path.startswith(var + "/"):
            path = home + path[len(var):]
    if path.startswith("~/"):
        path = home + path[1:]
    return os.path.normpath(path)


def is_marked(text):
    return any(l.startswith("#") and MARKER in l for l in text.splitlines())


def is_kits_own(text, name, home):
    """Marked by the kit, or an old hand-made wrapper of the same-named kit command."""
    if is_marked(text):
        return True
    target = exec_target(text, home)
    return (target is not None and os.path.basename(target) == name
            and target.endswith(os.sep + os.path.join("plugins", "routing-kit", "bin", name)))


def points_at_kit(text, name, kit_bin, home):
    target = exec_target(text, home)
    return target is not None and target == os.path.normpath(os.path.join(kit_bin, name))


def make_temp(dir_fd, name, text):
    """The wrapper under a temp name in the same folder (mode 755); returns that name."""
    tmp = ".%s.tmp.%d" % (name, os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o755, dir_fd=dir_fd)
    try:
        try:
            os.write(fd, text.encode("utf-8"))
            os.fchmod(fd, 0o755)
            os.fsync(fd)
        finally:
            os.close(fd)
    except BaseException:
        os.unlink(tmp, dir_fd=dir_fd)
        raise
    return tmp


def hook(stage, name):
    if HOOK[0] is not None:
        HOOK[0](stage, name)


def move_aside(dir_fd, name):
    """Move the entry NAME to a private name in the same folder and return that name (None if NAME is
    gone). The entry itself moves, so what is checked afterwards is exactly what was taken."""
    hook("before-aside", name)
    aside = ".%s.aside.%d.%s" % (name, os.getpid(), os.urandom(3).hex())
    try:
        os.rename(name, aside, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
    except FileNotFoundError:
        return None
    hook("after-aside", name)
    return aside


def put_back(dir_fd, aside, name):
    """Return a moved-aside file to its name without replacing anything. If the name was taken again,
    the file stays under its private name and a line says so."""
    try:
        os.link(aside, name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd, follow_symlinks=False)
    except FileExistsError:
        print("note: %s was taken again; the file that was there is kept as %s" % (name, aside),
              file=sys.stderr)
        return
    os.unlink(aside, dir_fd=dir_fd)


def publish(dir_fd, name, text, replace):
    """Put the wrapper at NAME. A new name is published with link(), which fails when the name
    appeared in the meantime (returns False: someone else made it). A kit-owned name is first moved
    aside, checked there, and replaced only if what was moved is the kit's own (returns False, with the
    file put back, if not)."""
    tmp = make_temp(dir_fd, name, text)
    try:
        if replace:
            aside = move_aside(dir_fd, name)
            if aside is not None:
                kind, old = read_small(dir_fd, aside)
                if kind != "file" or not is_kits_own(old, name, HOME_FOR_CHECKS[0]):
                    put_back(dir_fd, aside, name)
                    return False
                os.unlink(aside, dir_fd=dir_fd)
        try:
            os.link(tmp, name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd, follow_symlinks=False)
        except FileExistsError:
            return False
        return True
    finally:
        try:
            os.unlink(tmp, dir_fd=dir_fd)
        except OSError:
            pass


def clean_leftovers(dir_fd, home, dry_run):
    """Remove the kit's own wrappers left under a private aside name by an interrupted run."""
    if dry_run:
        return
    for entry in sorted(os.listdir(dir_fd)):
        m = ASIDE_RE.match(entry)
        if not m:
            continue
        kind, text = read_small(dir_fd, entry)
        if kind == "file" and is_kits_own(text, m.group(1), home):
            os.unlink(entry, dir_fd=dir_fd)


def mode_ok(dir_fd, name):
    return stat.S_IMODE(os.lstat(name, dir_fd=dir_fd).st_mode) == 0o755


def run_sync(folder, kit_bin, home, dry_run):
    changes = []
    dir_fd = open_folder(folder)
    try:
        clean_leftovers(dir_fd, home, dry_run)
        for name in kit_commands(kit_bin):
            if resolves_to_kit(name, kit_bin):
                continue
            want = wrapper_text(name, kit_bin)
            kind, text = read_small(dir_fd, name)
            if kind == "link":
                changes.append("skipped %s: a symlink of that name exists; the kit never replaces links" % name)
                continue
            if kind == "other" or (kind == "file" and not is_kits_own(text, name, home)):
                changes.append("skipped %s: a file of that name exists that the kit did not write" % name)
                continue
            if kind == "file" and text == want and mode_ok(dir_fd, name):
                continue
            verb = "write" if kind == "missing" else "replace"
            if not dry_run and not publish(dir_fd, name, want, kind != "missing"):
                changes.append("skipped %s: a file of that name exists that the kit did not write" % name)
                continue
            changes.append("%s %s" % (verb, os.path.join(folder, name)))
    finally:
        os.close(dir_fd)
    return changes


def run_undo(folder, kit_bin, home, dry_run):
    changes = []
    dir_fd = open_folder(folder)
    try:
        clean_leftovers(dir_fd, home, dry_run)
        for name in sorted(os.listdir(dir_fd)):
            if ASIDE_RE.match(name):
                continue
            kind, text = read_small(dir_fd, name)
            if kind != "file" or not is_marked(text):
                continue
            if not points_at_kit(text, name, kit_bin, home):
                continue
            if not dry_run:
                # Take the entry aside and check what was taken: only the kit's own wrapper goes.
                aside = move_aside(dir_fd, name)
                if aside is None:
                    continue
                kind, now = read_small(dir_fd, aside)
                if kind != "file" or not points_at_kit(now, name, kit_bin, home) or not is_marked(now):
                    put_back(dir_fd, aside, name)
                    continue
                os.unlink(aside, dir_fd=dir_fd)
            changes.append("removed %s" % os.path.join(folder, name))
    finally:
        os.close(dir_fd)
    return changes


def main():
    opts = parse_args(sys.argv[1:])
    home = os.environ.get("HOME") or os.path.expanduser("~")
    kit_home = os.environ.get("ROUTING_KIT_HOME") or os.path.join(home, ".config", "routing-kit")
    HOME_FOR_CHECKS[0] = home
    kit_bin = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin"))
    try:
        folder, why = choose_target(opts, home)
        if folder is None:
            print(why)
            return 0
        print("target folder: %s" % folder)
        if not opts["dry_run"]:
            sync_lock.acquire(kit_home)
        run = run_undo if opts["undo"] else run_sync
        changes = run(folder, kit_bin, home, opts["dry_run"])
    except Refused as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 2
    except (OSError, ValueError) as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1
    for line in changes:
        print(line)
    if not any(not c.startswith("skipped") for c in changes):
        print("no changes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
