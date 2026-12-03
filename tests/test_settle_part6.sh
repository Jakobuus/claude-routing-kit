#!/bin/bash
# Independent part 6 of settle; every original case runs once.
. "$(dirname "$0")/cases/settle_setup.sh"

# === finding 7: things outside the copy that live on its .git; submodule entries ================================
build linked-worktree
git -C "$WT" worktree add -q "$H/side" -b side 2>/dev/null; echo side-work > "$H/side/side.txt"; git -C "$H/side" add side.txt
unsaved_case "a linked worktree outside the copy" "another worktree uses this copy's git directory ($H/side)"
assert_eq "A  side.txt" "$(git -C "$H/side" status --porcelain 2>/dev/null)" "... the worktree outside still works, its index with it"
# build_sub NAME -- like build, in a repo whose base commit has a submodule entry `sub` (not checked out)
build_sub() {
  H=$(mktmp); export ROUTING_KIT_HOME="$H"; KIT_HOME="$H"
  SRC=$(mk_src_repo); mkdir "$SRC/sub"
  git -C "$SRC" update-index --add --cacheinfo "160000,$(git -C "$SRC" rev-parse HEAD),sub"; commit_in "$SRC" "a submodule entry"
  BASE=$(git -C "$SRC" rev-parse HEAD)
  RUN=$(run_export "$SRC" "$1") || { fail "fixture $1: export"; return 1; }
  WT="$RUN/wt"; echo new > "$WT/new.txt"
}
build_sub gitlink-kept; patch_it
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "a submodule entry left as the base has it: deleted"
build_sub gitlink-removed; rmdir "$WT/sub"; patch_it
assert_eq "0" "$(grep -c sub "$RUN/build.patch")" "(fixture) the patch does not hold the removal of the submodule entry"
unsaved_case "a submodule entry removed" "a submodule entry differs from the base commit, and a patch cannot hold that (sub)"
build gitlink-added; patch_it
git init -q "$WT/newsub"; echo s > "$WT/newsub/s.txt"; git -C "$WT/newsub" add s.txt; commit_in "$WT/newsub" "inner"
unsaved_case "a submodule (a nested repository) added" "no longer matches build.patch"

# === finding 9: only a whole answer of lsof's is an answer ======================================================
# what the real lsof does here, pinned: nothing open is exit 1 with nothing printed at all; something open
# is exit 0 with its table
quiet=$(mktmp)
lsof_out=$("$LSOF_REAL" +D "$quiet" 2>&1); assert_eq "1 " "$? $lsof_out" "the real lsof, nothing open in the folder: exit 1, nothing on either output"
assert_eq "idle" "$(kit_python3 "$LIBDIR/settle.py" busy "$quiet")" "... which settle reads as idle"
( cd "$quiet" && exec sleep 60 ) & holder=$!; wait_sleep $holder
lsof_out=$("$LSOF_REAL" +D "$quiet" 2>/dev/null); assert_eq "0 COMMAND" "$? $(printf '%s' "$lsof_out" | sed -n '1s/ .*//p')" "the real lsof, a process in the folder: exit 0 and a table"
assert_contains "$(kit_python3 "$LIBDIR/settle.py" busy "$quiet")" "busy: " "... which settle reads as busy"
{ kill $holder; wait $holder; } 2>/dev/null
# lsof_case NAME SCRIPT-BODY -- a stand-in lsof whose answer is not one of those: error, the copy kept
lsof_case() {
  build "lsof-$1"; shim=$(mktmp); printf '#!/bin/bash\n%s\n' "$2" > "$shim/lsof"; chmod +x "$shim/lsof"; before=$(tree "$WT")
  out=$(PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
  case "$rc $out" in "4 error: lsof "*) pass ;; *) fail "lsof $1: error (got [$rc $out])" ;; esac
  assert_eq "$before yes" "$(tree "$WT") $(quarantine_empty "$WT")" "lsof $1: the copy is where it was, untouched"
  assert_eq "unknown" "$(PATH="$shim:$PATH" kit_python3 "$LIBDIR/settle.py" busy "$WT" | sed 's/:.*//')" "lsof $1: run_copy_busy's look says unknown too"
}
lsof_case "exits 2 and says nothing" 'exit 2'
lsof_case "exits 0 and says nothing" 'exit 0'
lsof_case "exits 1 with a message on its error output" 'echo "lsof: status error" >&2; exit 1'
lsof_case "exits 1 with a warning about another place" 'echo "lsof: WARNING: cannot stat() smbfs file system /Volumes/elsewhere" >&2; exit 1'
lsof_case "is killed" 'kill -KILL $$'
lsof_case "prints its table header and fails" 'echo "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME"; exit 1'

# === finding 10: deleting never crosses into another file system, and changes no mode by name ===================
# a folder inside the copy that is on another file system (a mount point; a stand-in for the device test says
# so here): the copy is not deleted at all while it is seen in time
build mount-seen; mkdir "$WT/mnt"; echo outside > "$WT/mnt/data"; before=$(tree "$WT")
settle_py 'mnt = os.stat(os.path.join(WT, "mnt")).st_ino
safe_fs.other_device = lambda st, top: st.st_ino == mnt'
assert_eq 10 "$rc" "a mount point inside the copy: unsaved"
assert_contains "$out" "on another file system" "... the line says why"
assert_eq "$before yes" "$(tree "$WT") $(quarantine_empty "$WT")" "... the copy is back, whole"
# ... and one that appears when deleting has begun is not entered: deleting fails, what is left is partial
build mount-late; mkdir "$WT/node_modules/mnt"; echo outside > "$WT/node_modules/mnt/data"
settle_py 'mnt = os.stat(os.path.join(WT, "node_modules", "mnt")).st_ino
mark = quarantine.Taken.mark_deleting
def late(self):
    mark(self)
    safe_fs.other_device = lambda st, top: st.st_ino == mnt
quarantine.Taken.mark_deleting = late'
held=$(held_copy)
assert_eq 4 "$rc" "a mount point met while deleting: exit 4"
assert_contains "$out" "another file system" "... the line says why deleting stopped"
assert_eq "outside" "$(cat "$held/node_modules/mnt/data" 2>/dev/null)" "... it was not entered: what is in it is still there"
assert_contains "$("$SETTLE" --quarantined "$RUN")" "partial	$held	" "... what is left is listed as partial"
# delete_py PARENT NAME [HOOK] -- safe_fs.delete_disposable on PARENT/NAME; prints ok or the error
delete_py() {
  kit_python3 - "$LIBDIR" "$1" "$2" "${3:-}" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import safe_fs
named = []
real_chmod = os.chmod
def chmod(path, *args, **kwargs):
    if not isinstance(path, int) and not str(path).startswith('/proc/self/fd/'):
        named.append(path)
    return real_chmod(path, *args, **kwargs)
os.chmod = chmod
exec(sys.argv[4])
fd = os.open(sys.argv[2], os.O_RDONLY)
try:
    safe_fs.delete_disposable(fd, sys.argv[3])
    print('ok named=%d' % len(named))
except OSError as error:
    print('failed named=%d: %s' % (len(named), error.strerror or error))
PY
}
# folders their owner may not read or write go all the same, each given its owner's access through a
# descriptor of that very folder; no mode is changed by name
d=$(mktmp); mkdir -p "$d/t/r-x/in" "$d/t/-wx/in" "$d/t/--x/in" "$d/t/r--"; echo f > "$d/t/-wx/in/f"
chmod 500 "$d/t/r-x"; chmod 300 "$d/t/-wx"; chmod 100 "$d/t/--x"; chmod 400 "$d/t/r--"
assert_eq "ok named=0 yes" "$(delete_py "$d" t) $(gone "$d/t")" "folders of mode 500, 300, 100 and 400 are deleted, and no mode was changed by name"
# a folder that cannot be opened at all: on a system with no descriptor for it (macOS, mode 000) it is left as
# it is and the deletion fails; its mode is not changed by name, so nothing swapped in under that name can
# get the new mode
d=$(mktmp); mkdir -p "$d/t/closed/in" "$d/t/other"; chmod 000 "$d/t/closed"
res=$(delete_py "$d" t)
case "$(uname)" in
  Darwin)
    assert_contains "$res" "failed named=0: " "a folder of mode 000 (macOS): the deletion fails, no mode is changed by name"
    assert_eq "0" "$(test_mode "$d/t/closed")" "... and the folder keeps its mode" ;;
  *) assert_eq "ok named=0 yes" "$res $(gone "$d/t")" "a folder of mode 000: deleted through a descriptor, no mode changed by name" ;;
esac
chmod 700 "$d/t/closed" 2>/dev/null
# another folder takes a folder's name between the look at it and its opening: it is not the one that was
# looked at, so its mode is not touched and nothing in it is deleted
d=$(mktmp); mkdir -p "$d/t/x/in" "$d/elsewhere"; echo w > "$d/t/x/in/f"; chmod 500 "$d/t/x"
res=$(delete_py "$d" t 'real = safe_fs.read_folder
other = os.lstat(os.path.join(sys.argv[2], "elsewhere"))
safe_fs.read_folder = lambda fd, missing_ok=False: dict((n, other if n == "x" else s) for n, s in real(fd, missing_ok).items())')
assert_contains "$res" "failed named=0: it changed after it was checked" "a folder that is not the one that was looked at stops the deletion"
assert_eq "500 w" "$(test_mode "$d/t/x") $(cat "$d/t/x/in/f" 2>/dev/null)" "... its mode is not changed, and nothing in it is deleted"
chmod 700 "$d/t/x"
# a mount point directly below the folder being deleted, and the folder itself being one
d=$(mktmp); mkdir -p "$d/t/a" "$d/t/mnt/deep"; echo x > "$d/t/mnt/deep/f"
res=$(delete_py "$d" t 'mnt = os.stat(os.path.join(sys.argv[2], "t", "mnt")).st_ino
safe_fs.other_device = lambda st, top: st.st_ino == mnt')
assert_contains "$res" "failed named=0: " "delete_tree stops at a folder on another file system"
assert_contains "$res" "another file system" "... and says so"
assert_eq "x" "$(cat "$d/t/mnt/deep/f" 2>/dev/null)" "... nothing in it is deleted"

# === finding 12: putting a copy back never replaces anything ====================================================
d=$(mktmp); mkdir "$d/src" "$d/empty"; echo w > "$d/src/f"; ino=$(test_inode "$d/empty")
res=$(kit_python3 - "$LIBDIR" "$d" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import safe_fs
fd = os.open(sys.argv[2], os.O_RDONLY)
try:
    safe_fs.rename_noreplace('src', 'empty', fd, fd)
    print('renamed')
except FileExistsError:
    print('refused')
safe_fs.rename_noreplace('src', 'free', fd, fd)
print(sorted(os.listdir(fd)))
PY
)
assert_eq "refused
['empty', 'free']" "$res" "a rename that must not replace: refused onto an empty folder, done onto a free name"
assert_eq "$ino w" "$(test_inode "$d/empty") $(cat "$d/free/f")" "... the empty folder is the one that was there, the moved one is whole"
# an empty folder appears under the copy's old name at the very moment it is put back
build squat-empty; echo late >> "$WT/a.txt"; want=$(tree "$WT")
settle_py '
back, real_lstat = quarantine.Taken.put_back, quarantine.lstat
def squat(self):
    os.mkdir(WT)
    quarantine.lstat = lambda name, dir_fd: None if name == os.path.basename(WT) else real_lstat(name, dir_fd)
    return back(self)
quarantine.Taken.put_back = squat'
held=$(held_copy)
assert_eq 4 "$rc" "an empty folder appears under the old name as the copy is put back: exit 4"
assert_eq "$want" "$(tree "$held")" "... the copy stays in quarantine, whole"
assert_eq "" "$(ls -A "$WT" 2>/dev/null)" "... and the empty folder was not replaced by it"
rmdir "$WT"; "$SETTLE" --recover "$RUN" >/dev/null
assert_eq "$want" "$(tree "$WT")" "... once the name is free, --recover puts the copy back"

# === finding 13: no bytecode is written beside the kit's own files ===============================================
assert_eq "1" "$(grep -c -- '"\$KIT_PYTHON3_BIN" -I -B ' "$SETTLE")" "kit-settle starts Python with -B (and -I)"
for py in /opt/homebrew/bin/python3 /usr/local/bin/python3 "$(command -v python3)"; do
  [ -x "$py" ] && [ "$("$py" -I -c 'import sys; print(sys.dont_write_bytecode)' 2>/dev/null)" = False ] || continue
  inst=$(mktmp); cp -R "$LIBDIR" "$inst/lib"; find "$inst/lib" -name __pycache__ -prune -exec rm -r {} +
  "$py" -I "$inst/lib/settle.py" quarantined "$H" >/dev/null 2>&1
  "$py" -I "$inst/lib/workspace_files.py" leftovers-count "$H" >/dev/null 2>&1
  assert_eq "" "$(find "$inst/lib" -name '*.pyc')" "a Python that writes bytecode by default writes none for settle or workspace_files ($py)"
  break
done

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
