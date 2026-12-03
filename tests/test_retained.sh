#!/bin/bash
# kit-retained: list the retained build copies, and prune them when told how old (the explicit
# command; kit-tidy is what deletes by itself, see test_tidy.sh). Every section works in a kit home of
# its own; the harness removes them all at the end.
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="$ROOT/plugins/routing-kit/bin/kit-retained"
DOCTOR="$ROOT/plugins/routing-kit/bin/kit-doctor"
LIB="$ROOT/plugins/routing-kit/lib/retained.py"
. "$ROOT/plugins/routing-kit/bin/kit-common"
now=$(date +%s)
newhome() { # a fresh kit home; sets T, R and ROUTING_KIT_HOME
  T=$(mktmp)
  export ROUTING_KIT_HOME="$T/home"
  R="$T/home/retained"
}
mkcopy() { # NAME AGE_DAYS: a retained copy with its note
  mkdir -p "$R/$1/sub"
  echo work > "$R/$1/sub/file.txt"
  printf 'retained_at=%s\nretained=x\nfrom=/somewhere/%s/wt\nwhy=test copy %s\n' "$((now - $2 * 86400 - 60))" "$1" "$1" > "$R/$1.why"
}

# --- nothing retained yet
newhome
out=$("$BIN" list 2>&1)
assert_eq 0 "$?" "list with no retained folder exits 0"
assert_contains "$out" "kit-retained: 0 retained" "list with nothing retained says so"
out=$("$BIN" prune --older-than 1 2>&1)
assert_eq 0 "$?" "prune with no retained folder exits 0"

# --- list, usage, and what prune may touch
newhome
mkcopy old-run 40
mkcopy mid-run 10
mkcopy new-run 0
mkdir -p "$R/no-note"; echo work > "$R/no-note/file.txt"
mkdir -p "$T/outside/precious"; echo keep > "$T/outside/precious/keep.txt"
ln -s "$T/outside/precious" "$R/link-out"
printf 'retained_at=1\nwhy=link\n' > "$R/link-out.why"
mkdir -p "$T/home/runs/some-run/wt"; echo keep > "$T/home/runs/some-run/wt/keep.txt"
mkdir -p "$R/old-run/readonly"; echo x > "$R/old-run/readonly/f"; chmod 555 "$R/old-run/readonly"

out=$("$BIN" list 2>&1)
assert_contains "$out" "old-run	needs a look	test copy old-run" "list shows name, state and reason"
assert_contains "$out" "40d	" "list shows the age in days"
assert_contains "$out" "kit-retained: 4 retained" "list counts the copies (links are not copies)"
assert_eq "" "$(printf '%s\n' "$out" | grep 'link-out')" "list leaves links out"

# DAYS is required, a whole number of 1 or more: no default, nothing deleted without it.
for args in "prune" "prune --older-than" "prune --older-than soon" "prune --older-than -1" "prune 30" \
  "prune --older-than 30 extra" "delete" "" "prune --older-than 0" "prune --older-than 00" \
  "prune --older-than 1.5" "prune --older-than 0x10" "prune --older-than 1234567"; do
  $BIN $args >/dev/null 2>&1
  assert_eq 2 "$?" "bad usage exits 2: [$args]"
done
assert_eq true "$([ -f "$R/old-run/sub/file.txt" ] && [ -f "$R/mid-run/sub/file.txt" ] && echo true)" "bad usage deletes nothing"

out=$("$BIN" prune --older-than 30 2>&1)
assert_eq 0 "$?" "prune exits 0"
assert_eq true "$([ ! -e "$R/old-run" ] && [ ! -e "$R/old-run.why" ] && echo true)" "prune deletes the copy older than DAYS, read-only parts and note included"
assert_eq true "$([ -f "$R/mid-run/sub/file.txt" ] && [ -f "$R/mid-run.why" ] && [ -f "$R/new-run/sub/file.txt" ] && echo true)" "prune keeps younger copies"
assert_eq true "$([ -f "$R/no-note/file.txt" ] && echo true)" "prune never deletes a copy of unknown age"
assert_contains "$out" "age unknown, not pruned" "prune says which copy it could not date"
assert_contains "$out" "kit-retained: pruned 1, kept 3" "prune reports what it did"
assert_eq true "$([ -L "$R/link-out" ] && [ -f "$T/outside/precious/keep.txt" ] && echo true)" "prune leaves a link alone and never follows it"
assert_eq true "$([ -f "$T/home/runs/some-run/wt/keep.txt" ] && echo true)" "prune touches nothing outside retained"
assert_eq "" "$(ls -A "$R" | grep '^\.settling$')" "no quarantine folder is left after a prune"

out=$("$BIN" prune --older-than 1 2>&1)
assert_eq true "$([ ! -e "$R/mid-run" ] && [ -f "$R/new-run/sub/file.txt" ] && [ -f "$R/no-note/file.txt" ] && echo true)" "prune --older-than 1 deletes only dated copies older than a day"
assert_eq true "$([ -f "$T/outside/precious/keep.txt" ] && [ -f "$T/home/runs/some-run/wt/keep.txt" ] && echo true)" "still nothing outside retained is touched"

# --- review finding 4: DAYS is decimal. 010 is ten days, not eight; 08 is eight, not an error.
newhome
mkcopy nine-days 9
mkcopy seven-days 7
out=$("$BIN" prune --older-than 010 2>&1)
assert_eq 0 "$?" "prune --older-than 010 exits 0"
assert_eq true "$([ -f "$R/nine-days/sub/file.txt" ] && echo true)" "010 means ten days: a nine-day-old copy stays"
out=$("$BIN" prune --older-than 08 2>&1)
assert_eq 0 "$?" "prune --older-than 08 exits 0"
assert_eq true "$([ ! -e "$R/nine-days" ] && [ -f "$R/seven-days/sub/file.txt" ] && echo true)" "08 means eight days: nine days goes, seven stays"

# --- review finding 5: a retained_at that is not a plain, sane time is an unknown age.
newhome
n=0
for at in 99999999999999999999999999999999 "$((now + 86400))" 0 -5 12abc "" 007; do
  n=$((n + 1)); mkdir -p "$R/odd-$n"; echo work > "$R/odd-$n/file.txt"
  printf 'retained_at=%s\nwhy=odd\n' "$at" > "$R/odd-$n.why"
done
mkdir -p "$R/odd-nokey"; echo work > "$R/odd-nokey/file.txt"; printf 'why=no time at all\n' > "$R/odd-nokey.why"
mkcopy dated 40
out=$("$BIN" prune --older-than 30 2>&1)
assert_eq 0 "$?" "prune with unusable times exits 0"
assert_eq 8 "$(find "$R" -mindepth 2 -maxdepth 2 -name file.txt -path '*/odd-*' | wc -l | tr -d ' ')" "copies with an unusable retained_at are never pruned"
assert_eq "" "$(printf '%s\n' "$out" | grep -i 'integer expression')" "no shell arithmetic on the recorded time"
assert_contains "$out" "age unknown, not pruned: odd-1" "prune names a copy with an unusable time"
assert_eq true "$([ ! -e "$R/dated" ] && echo true)" "the properly dated old copy next to them is pruned"

# --- review finding 2: what is deleted is the very folder whose age was read, reached through
# the opened retained folder. Swapping the folder or the copy after the checks changes nothing.
# (a) A stand-in `chmod` on PATH makes the swap at the moment the old code had finished its
#     checks: retained becomes a link to another folder that holds a child of the same name.
newhome
mkcopy swap-root 40
mkdir -p "$T/victim/swap-root" "$T/shim"; echo outside > "$T/victim/swap-root/keep.txt"
cat > "$T/shim/chmod" <<SHIM
#!/bin/bash
if [ -d "$R" ] && [ ! -L "$R" ]; then mv "$R" "$T/retained.aside" && ln -s "$T/victim" "$R"; fi
exec /bin/chmod "\$@"
SHIM
chmod +x "$T/shim/chmod"
PATH="$T/shim:$PATH" "$BIN" prune --older-than 30 >/dev/null 2>&1
assert_eq outside "$(cat "$T/victim/swap-root/keep.txt" 2>/dev/null)" "a retained folder swapped for a link mid-prune is not followed"

# prune_with BODY: runs prune 30 with BODY as the code that runs between the checks and the move.
prune_with() {
  "$KIT_PYTHON3_BIN" -I - "$LIB" "$T/home" "$T" <<PY
import importlib.util, os, sys, time
spec = importlib.util.spec_from_file_location('retained', sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
home, t = sys.argv[2], sys.argv[3]
def swap(root_fd, name):
$1
m.before_move = swap
sys.exit(m.prune(home, 30))
PY
}
# (b) The same swap in the new code's own gap.
newhome
mkcopy swap-root 40
mkdir -p "$T/victim/swap-root"; echo outside > "$T/victim/swap-root/keep.txt"
prune_with "    os.rename(home + '/retained', t + '/retained.aside'); os.symlink(t + '/victim', home + '/retained')" >/dev/null 2>&1
assert_eq outside "$(cat "$T/victim/swap-root/keep.txt" 2>/dev/null)" "swap in the gap: the outside folder is untouched"
# (c) The copy is replaced by a fresh one of the same name, with a fresh note, in the gap: the
#     fresh copy is not deleted on the strength of the old copy's age.
newhome
mkcopy swap-copy 40
prune_with "    os.rename(home + '/retained/' + name, t + '/old-copy'); os.mkdir(home + '/retained/' + name)
    open(home + '/retained/' + name + '/fresh.txt', 'w').write('fresh')
    open(home + '/retained/' + name + '.why', 'w').write('retained_at=%d' % time.time())" >/dev/null 2>&1
assert_eq fresh "$(cat "$R/swap-copy/fresh.txt" 2>/dev/null)" "a fresh copy that took the name in the gap is not deleted"
assert_eq true "$([ -f "$T/old-copy/sub/file.txt" ] && echo true)" "the copy that was moved away is not deleted either"
# (d) The same replacement against the old code, through a stand-in chmod.
newhome
mkcopy swap-shim 40
mkdir -p "$T/shim"
cat > "$T/shim/chmod" <<SHIM
#!/bin/bash
if [ ! -e "$T/old-shim" ] && [ -d "$R/swap-shim" ]; then
  mv "$R/swap-shim" "$T/old-shim"; mkdir -p "$R/swap-shim"; echo fresh > "$R/swap-shim/fresh.txt"
  printf 'retained_at=%s\nwhy=fresh\n' "\$(date +%s)" > "$R/swap-shim.why"
fi
exec /bin/chmod "\$@"
SHIM
chmod +x "$T/shim/chmod"
PATH="$T/shim:$PATH" "$BIN" prune --older-than 30 >/dev/null 2>&1
if [ -e "$T/old-shim" ]; then
  assert_eq fresh "$(cat "$R/swap-shim/fresh.txt" 2>/dev/null)" "a fresh copy swapped in by a stand-in chmod is not deleted"
else
  pass  # the new code never runs chmod, so this swap cannot happen; (c) covers its own gap
fi

# --- a retained folder that is itself a link is not trusted
newhome
mkdir -p "$T/real-retained/dated"; printf 'retained_at=1\n' > "$T/real-retained/dated.why"
mkdir -p "$T/home"; ln -s "$T/real-retained" "$R"
"$BIN" prune --older-than 1 >/dev/null 2>&1
assert_eq true "$([ -d "$T/real-retained/dated" ] && echo true)" "prune does nothing when retained is a link"

# --- kit-doctor: the full report counts retained copies and their size; the fast run leaves them out
newhome
out=$("$DOCTOR" --home-claude "$T/none" --home-codex "$T/none" --home-gemini "$T/none" --repos-root "$T/none" 2>&1)
assert_eq "" "$(printf '%s\n' "$out" | grep retained)" "doctor says nothing when nothing is retained"
mkcopy doc-one 1
mkcopy doc-two 2
out=$("$DOCTOR" --home-claude "$T/none" --home-codex "$T/none" --home-gemini "$T/none" --repos-root "$T/none" 2>&1)
assert_contains "$out" "kept build copies need a look: 2 (" "doctor counts retained copies that need a look"
assert_contains "$out" "of work that could not be saved as a patch); kit-retained list --needs-look" "doctor says what it means and gives the command"
out=$("$DOCTOR" --fast --home-claude "$T/none" --home-codex "$T/none" --home-gemini "$T/none" --repos-root "$T/none" 2>&1)
assert_eq "" "$(printf '%s\n' "$out" | grep retained)" "doctor --fast does not walk retained copies"

# ======================================================================================
# Classes, --repo, --dry-run, prune and the lock, what a killed prune leaves, profile retained_days
# ======================================================================================
PY="$KIT_PYTHON3_BIN"
# touch_tree DIR EPOCH: every entry of DIR, and DIR itself, gets that mtime (links not followed).
touch_tree() {
  "$PY" -I - "$1" "$2" <<'PYE'
import os, sys
root, at = sys.argv[1], float(sys.argv[2])
for top, dirs, files in os.walk(root):
    for n in dirs + files:
        os.utime(os.path.join(top, n), (at, at), follow_symlinks=False)
os.utime(root, (at, at), follow_symlinks=False)
PYE
}
# mkx NAME AGE_DAYS KEEP [REPO]: a copy with a full new-style note, every file older than checked_at.
mkx() {
  local at=$((now - $2 * 86400 - 60))
  mkdir -p "$R/$1/sub"; echo work > "$R/$1/sub/file.txt"
  touch_tree "$R/$1" "$((at - 100))"
  { printf 'retained_at=%s\nretained=x\nfrom=/somewhere/%s/wt\n' "$at" "$1"
    printf 'keep=%s\nchecked_at=%s\nbase=abc\n' "$3" "$((at - 5))"
    [ -z "${4:-}" ] || printf 'repo=%s\n' "$4"
    printf 'why=run ended; kept: test %s\n' "$3"; } > "$R/$1.why"
}
exists() { [ -e "$R/$1" ] && echo yes || echo no; }

# --- one function gives the class, old notes and new
py_class() { "$PY" -I -c "
import importlib.util, sys
s = importlib.util.spec_from_file_location('retained', sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(m.copy_class({'why': sys.argv[2]} if len(sys.argv) < 4 else {'why': sys.argv[2], 'keep': sys.argv[3]}))" "$LIB" "$@"; }
assert_eq leftovers "$(py_class 'kit-codex-build ended (exit 0); kept: files the patch does not hold: _sync/__pycache__/apply_ideas.cpython-312.pyc (ignored by git, not in build.patch), ...')" "old note: files the patch does not hold is leftovers"
assert_eq unsaved "$(py_class 'kit-codex-build (Paseo) finished; kept: an agent may still be open in it: another open agent may be in this workspace (a child agent, or one created since the run started), or the agents could not be read')" "old note: an old agent-open note is unsaved (its patch was never checked)"
assert_eq unsaved "$(py_class 'kit-codex-build ended (exit 0); kept: no build.patch saved')" "old note: no build.patch saved is unsaved"
assert_eq unsaved "$(py_class 'run ended')" "old note: run ended is unsaved"
assert_eq unsaved "$(py_class '')" "no reason at all is unsaved"
assert_eq agent-open "$(py_class 'x' agent-open)" "a keep= value wins"
assert_eq leftovers "$(py_class 'run ended' leftovers)" "keep=leftovers wins over the text"
assert_eq unsaved "$(py_class 'kept: files the patch does not hold: a' nonsense)" "an unknown keep= value is unsaved, never guessed from the text"

# --- retain writes keep, repo, base, checked_at; an old caller with only a reason still works
newhome
mkdir -p "$T/home/runs/r1/wt" "$T/home/runs/r2/wt"; echo a > "$T/home/runs/r1/wt/f"; echo b > "$T/home/runs/r2/wt/f"
"$PY" -I "$LIB" retain "$T/home" "$T/home/runs/r1" "old style" >/dev/null
note=$(cat "$R/r1.why")
assert_contains "$note" "keep=unsaved" "retain with only a reason: class unsaved"
assert_eq "" "$(printf '%s\n' "$note" | grep '^repo=')" "retain with only a reason: no repo line"
"$PY" -I "$LIB" retain "$T/home" "$T/home/runs/r2" "new style" leftovers /some/repo abc123 1700000000 >/dev/null
note=$(cat "$R/r2.why")
assert_contains "$note" "keep=leftovers" "retain with a class: written"
assert_contains "$note" "repo=/some/repo" "retain with a repo: written"
assert_contains "$note" "base=abc123" "retain with a base: written"
assert_contains "$note" "checked_at=1700000000" "retain with checked_at: written"
"$PY" -I "$LIB" retain "$T/home" "$T/home/runs/none" "x" bogus >/dev/null 2>&1
assert_eq 1 "$?" "retain with a missing copy still returns 1"

# --- fix round 3: the move into retained is safe_fs's no-replace rename: a name that was taken in the
# meantime (an empty folder included) is never replaced; the copy stays where it was and no note is left
newhome
mkdir -p "$T/home/runs/nr/wt" "$R"; echo a > "$T/home/runs/nr/wt/f"
out=$("$PY" -I - "$ROOT/plugins/routing-kit/lib" "$T/home" <<'PYE' 2>&1
import os, sys
sys.path.insert(0, sys.argv[1])
import retained, safe_fs
calls = []
def taken(src, dst, src_dir_fd, dst_dir_fd):
    calls.append((src, dst))
    raise FileExistsError(17, 'exists', dst)
safe_fs.rename_noreplace = taken
print('rc', retained.retain(sys.argv[2], os.path.join(sys.argv[2], 'runs', 'nr'), 'why'), 'calls', len(calls))
PYE
)
assert_contains "$out" "rc 1 calls 1" "retain moves the copy with safe_fs.rename_noreplace; a taken name is refused (returns 1)"
assert_eq "yes no no" "$([ -f "$T/home/runs/nr/wt/f" ] && echo yes || echo no) $([ -e "$R/nr.why" ] && echo yes || echo no) $([ -e "$T/home/runs/nr/retained-at" ] && echo yes || echo no)" "and the copy is where it was, with no note and no retained-at"
"$PY" -I "$LIB" retain "$T/home" "$T/home/runs/nr" "real" >/dev/null
assert_eq "yes yes" "$([ -f "$R/nr/f" ] && echo yes || echo no) $([ -s "$T/home/runs/nr/retained-at" ] && echo yes || echo no)" "and a free name still works as before"

# --- expire is gone: with the copy deleted at the end of the run there is no "days" setting left
newhome
mkx lo-old 5 leftovers
"$BIN" expire >/dev/null 2>&1; assert_eq 2 "$?" "kit-retained expire is a usage error now"
"$BIN" expire --days 3 >/dev/null 2>&1; assert_eq 2 "$?" "kit-retained expire --days is too"
"$PY" -I "$LIB" expire "$T/home" >/dev/null 2>&1; assert_eq 2 "$?" "and so is retained.py expire"
assert_eq yes "$(exists lo-old)" "nothing was deleted"
assert_contains "$("$BIN" 2>&1)" "usage: kit-retained list" "the usage line names list and prune only"
case "$("$BIN" 2>&1)" in *expire*) fail "the usage line still names expire" ;; *) pass ;; esac

# --- old notes (no keep=) and new: what the list says is the policy's answer, and a hint alone settles nothing
# mkknown NAME AGE_DAYS KEEP [REPO]: a copy whose run record, repo and base are all known (KEEP old: a note from
# before classes existed, the repo in the run's manifest, the base in the record's export-base)
BASE_ID=0123456789abcdef0123456789abcdef01234567
mkknown() {
  local at=$((now - $2 * 86400 - 60)) repo=${4:-$T/repo-of-$1}
  mkdir -p "$R/$1/sub" "$T/home/runs/$1" "$repo"; echo work > "$R/$1/sub/file.txt"
  case "$3" in
    old) printf '{"repo":"%s"}\n' "$repo" > "$T/home/runs/$1/manifest.json"; echo "$BASE_ID" > "$T/home/runs/$1/export-base"
         printf 'retained_at=%s\nretained=x\nfrom=%s/home/runs/%s/wt\nwhy=kit-codex-build ended (exit 0); kept: files the patch does not hold: a/__pycache__/x.pyc (ignored by git, not in build.patch)\n' "$at" "$T" "$1" > "$R/$1.why" ;;
    *) printf 'retained_at=%s\nretained=x\nfrom=%s/home/runs/%s/wt\nkeep=%s\nrepo=%s\nbase=%s\nchecked_at=%s\nwhy=run ended; kept: test %s\n' "$at" "$T" "$1" "$3" "$repo" "$BASE_ID" "$at" "$3" > "$R/$1.why" ;;
  esac
}
newhome
mkknown leg-ok 5 old
mkknown leg-norecord 5 old; rm -r "$T/home/runs/leg-norecord"
mkknown leg-norepo 5 old; echo '{}' > "$T/home/runs/leg-norepo/manifest.json"
mkknown leg-nobase 5 old; rm "$T/home/runs/leg-nobase/export-base"
mkknown leg-shortbase 5 old; echo abc > "$T/home/runs/leg-shortbase/export-base"
mkknown leg-repogone 5 old; rmdir "$T/repo-of-leg-repogone"
out=$("$BIN" list 2>&1)
assert_contains "$out" "leg-ok	settled at the next tidy	" "an old leftovers note with its record, repo and base: settled at the next tidy"
for n in leg-norecord leg-norepo leg-nobase leg-shortbase leg-repogone; do
  assert_contains "$out" "$n	needs a look	" "an old leftovers note without a fact the proof needs is never settled: $n"
done
assert_contains "$out" "the repo it was made from is not known" "the list says which fact is missing"

# --- prune holds no lock on the retained folder while a tree is being deleted
lockprobe() { # CMD: runs prune/expire with a hook that tries the lock while the delete runs
  "$PY" -I - "$LIB" "$T/home" "$1" <<'PYE'
import fcntl, importlib.util, os, sys
spec = importlib.util.spec_from_file_location('retained', sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
home, what = sys.argv[2], sys.argv[3]
def probe(*args):
    fd = os.open(home + '/retained', os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        print('LOCK-FREE')
    except OSError:
        print('LOCK-HELD')
    finally:
        os.close(fd)
m.during_delete = probe
sys.exit(m.prune(home, 30))
PYE
}
newhome; mkcopy lk 40
out=$(lockprobe prune 2>&1)
assert_contains "$out" "LOCK-FREE" "prune: the lock is released before the tree is deleted"
assert_eq "" "$(printf '%s' "$out" | grep LOCK-HELD)" "prune: the lock was not held during deletion"
assert_eq no "$(exists lk)" "prune through the probe still deleted the copy"
# a build that ends meanwhile can retain its copy: retain from a second process in the middle
newhome; mkx lk2 40 leftovers
mkdir -p "$T/home/runs/mid/wt"; echo w > "$T/home/runs/mid/wt/f"
"$PY" -I - "$LIB" "$T/home" <<'PYE' >/dev/null 2>&1
import importlib.util, subprocess, sys
spec = importlib.util.spec_from_file_location('retained', sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
home = sys.argv[2]
def meanwhile(*args):
    r = subprocess.run([sys.executable, '-I', sys.argv[1], 'retain', home, home + '/runs/mid', 'meanwhile'], timeout=20, capture_output=True)
    open(home + '/meanwhile-rc', 'w').write(str(r.returncode))
m.during_delete = meanwhile
m.prune(home, 30)
PYE
assert_eq 0 "$(cat "$T/home/meanwhile-rc" 2>/dev/null)" "a copy can be retained while another is being deleted"
assert_eq "yesno" "$(exists mid)$(exists lk2)" "the retained copy is there, the expired one is gone"

# --- review 2, finding 12: no folder is deleted because of the name of the place it lies in. What an earlier
# version left in .verified ("checked, may be deleted by any run") or .trash is never deleted; it is listed.
newhome
mkx fresh 0 unsaved
mkdir -p "$R/.verified/half.1.1/sub" "$R/.trash/odd.1.1/sub"; echo a > "$R/.verified/half.1.1/sub/f"; echo b > "$R/.trash/odd.1.1/sub/f"
"$BIN" prune --older-than 30 >/dev/null 2>&1
"$BIN" prune --older-than 1 >/dev/null 2>&1
"$PY" -I "$ROOT/plugins/routing-kit/lib/tidy.py" run "$T/home" >/dev/null 2>&1
assert_eq "a" "$(cat "$R/.verified/half.1.1/sub/f" 2>/dev/null)" "a folder in .verified is not adopted for deletion by prune or by kit-tidy"
assert_eq "b" "$(cat "$R/.trash/odd.1.1/sub/f" 2>/dev/null)" "nor is one in .trash"
out=$("$BIN" list --needs-look 2>&1)
assert_contains "$out" "$R/.verified/half.1.1	needs a look	" "it is listed as needing a look, with where it is"
assert_contains "$out" "$R/.trash/odd.1.1	needs a look	" "and so is the one in .trash"
assert_contains "$out" "; 3 need a look (" "both are counted with the unsaved copy"

# --- review 2, finding 12: a prune that is killed after it took the copy aside leaves it reported, not lost
crash_prune() { # prune 30 that dies at the moment the copy has been taken aside
  "$PY" -I - "$LIB" "$T/home" <<'PYE'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('retained', sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.during_delete = lambda path: os._exit(9)
m.prune(sys.argv[2], 30)
PYE
}
newhome; mkcopy crashed 40
crash_prune >/dev/null 2>&1
assert_eq 9 "$?" "(fixture) the prune died"
assert_eq no "$(exists crashed)" "(fixture) with the copy taken aside"
out=$("$BIN" list --needs-look 2>&1)
assert_contains "$out" "$R/.settling/crashed." "the copy of a prune that was killed is listed, with where it is"
assert_contains "$out" "; 1 need a look (" "and counted for the warning"
assert_eq "work" "$(cat "$R"/.settling/crashed.*/sub/file.txt 2>/dev/null)" "nothing of it is deleted"
"$BIN" prune --older-than 9999 >/dev/null 2>&1
assert_eq "work" "$(cat "$R/crashed/sub/file.txt" 2>/dev/null)" "the next prune puts it back under its name, whole"
assert_eq "" "$(ls -A "$R" | grep '^\.settling$')" "and the quarantine folder is gone"
"$BIN" prune --older-than 30 >/dev/null 2>&1
assert_eq no "$(exists crashed)" "and it can be pruned like any other copy"

# --- a copy that cannot be deleted: exit 4; what is left is listed, put back by the next run, and deleted then
if command -v chflags >/dev/null 2>&1; then
  newhome
  mkx stuck 40 leftovers
  chflags uchg "$R/stuck/sub/file.txt"
  out=$("$BIN" prune --older-than 30 2>&1)
  assert_eq 4 "$?" "prune exits 4 when a copy could not be deleted"
  assert_contains "$out" "could not delete stuck" "and says which"
  assert_contains "$out" "$R/.settling/stuck." "and where what is left of it is"
  assert_contains "$("$BIN" list --needs-look 2>&1)" "$R/.settling/stuck." "what is left is listed as needing a look"
  chflags nouchg "$R/.settling/"*/sub/file.txt
  "$BIN" prune --older-than 30 >/dev/null 2>&1
  assert_eq 0 "$?" "the next run exits 0"
  assert_eq "" "$(ls -A "$R")" "the next run puts it back and finishes deleting it, note and quarantine folder included"
fi

# --- review 2, finding 13: a pipe where a note should be does not stall a listing or a prune
newhome; mkcopy plain 40
mkdir -p "$R/piped"; echo w > "$R/piped/f"; mkfifo "$R/piped.why"
out=$(run_with_timeout 30 "$BIN" list 2>&1); code=$?
[ "$code" != 124 ] && pass || fail "kit-retained list hangs on a pipe at a note path"
assert_contains "$out" "piped	age unknown	" "the copy with a pipe for a note is listed, its age unknown"
run_with_timeout 30 "$BIN" prune --older-than 30 >/dev/null 2>&1; code=$?
[ "$code" != 124 ] && pass || fail "kit-retained prune hangs on a pipe at a note path"
assert_eq "yes no" "$(exists piped) $(exists plain)" "prune leaves the copy whose note cannot be read and prunes the dated one"

# --- review 2, finding 12: no mode is ever changed through a link. On a system that cannot change a mode
# without following links, a folder that is swapped for a link at that moment is left, and so is its target.
newhome; mkdir -p "$T/outside"; chmod 500 "$T/outside"; mkdir -p "$T/tree/locked"; chmod 000 "$T/tree/locked"
"$PY" -I - "$LIB" "$T" <<'PYE' >/dev/null 2>&1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('retained', sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
t = sys.argv[2]
real_chmod = os.chmod
def chmod(path, mode, *, dir_fd=None, follow_symlinks=True):
    if not follow_symlinks:   # this system cannot; and the locked folder is swapped for a link right now
        if path == 'locked':
            os.rmdir(t + '/tree/locked'); os.symlink(t + '/outside', t + '/tree/locked')
        raise NotImplementedError
    return real_chmod(path, mode, dir_fd=dir_fd)
os.chmod = chmod
fd = os.open(t, os.O_RDONLY)
try:
    m.delete_tree(fd, 'tree')
except OSError:
    pass
PYE
assert_eq 500 "$(test_mode "$T/outside")" "a folder outside keeps its mode when a locked folder is swapped for a link to it"
chmod 700 "$T/outside"; [ -L "$T/tree/locked" ] || chmod 700 "$T/tree/locked" 2>/dev/null

# --- prune --repo / --dry-run, and expire is repo-blind
newhome
mkx a-new 40 unsaved /repos/a
mkx b-new 40 unsaved /repos/b
mkx c-unknown 40 unsaved
mkcopy d-legacy-a 40
mkdir -p "$T/home/runs/d-legacy-a"; printf '{"repo":"/repos/a"}\n' > "$T/home/runs/d-legacy-a/manifest.json"
sed -i.bak "s|^from=.*|from=$T/home/runs/d-legacy-a/wt|" "$R/d-legacy-a.why"; rm -f "$R/d-legacy-a.why.bak"
mkcopy e-legacy-nomanifest 40
sed -i.bak "s|^from=.*|from=$T/home/runs/e-legacy-nomanifest/wt|" "$R/e-legacy-nomanifest.why"; rm -f "$R/e-legacy-nomanifest.why.bak"
mkcopy f-legacy-b 40
mkdir -p "$T/home/runs/f-legacy-b"; printf '{"repo":"/repos/b"}\n' > "$T/home/runs/f-legacy-b/manifest.json"
sed -i.bak "s|^from=.*|from=$T/home/runs/f-legacy-b/wt|" "$R/f-legacy-b.why"; rm -f "$R/f-legacy-b.why.bak"
mkcopy g-legacy-link 40
mkdir -p "$T/outside" "$T/home/runs/g-legacy-link"; printf '{"repo":"/repos/a"}\n' > "$T/outside/m.json"; ln -s "$T/outside/m.json" "$T/home/runs/g-legacy-link/manifest.json"
sed -i.bak "s|^from=.*|from=$T/home/runs/g-legacy-link/wt|" "$R/g-legacy-link.why"; rm -f "$R/g-legacy-link.why.bak"
mkcopy h-legacy-elsewhere 40   # from= is not under this kit home's runs folder: repo unknown
out=$("$BIN" prune --older-than 30 --repo /repos/a --dry-run 2>&1)
assert_eq 0 "$?" "prune --dry-run exits 0"
assert_contains "$out" "would delete a-new" "dry run: a note's own repo matches"
assert_contains "$out" "would delete d-legacy-a" "dry run: an old note takes the repo from the run's manifest"
assert_contains "$out" "unsaved" "dry run shows the class"
assert_eq "" "$(printf '%s\n' "$out" | grep 'would delete' | grep -v 'a-new\|d-legacy-a')" "dry run names only the copies of that repo"
assert_eq "yesyesyes" "$(exists a-new)$(exists d-legacy-a)$(exists b-new)" "dry run deletes nothing"
"$BIN" prune --older-than 30 --repo /repos/a >/dev/null 2>&1
assert_eq "nono" "$(exists a-new)$(exists d-legacy-a)" "prune --repo deletes that repo's copies, a manifest-derived repo included"
assert_eq "yesyesyesyesyes" "$(exists b-new)$(exists c-unknown)$(exists e-legacy-nomanifest)$(exists f-legacy-b)$(exists g-legacy-link)" "the other repos' copies, unknown repos, a missing manifest and a linked manifest are untouched"
assert_eq yes "$(exists h-legacy-elsewhere)" "a copy that did not come from this home's runs has an unknown repo"
"$BIN" prune --older-than 30 --repo /repos/none >/dev/null 2>&1
assert_eq yes "$(exists c-unknown)" "an unknown repo never matches --repo"
"$BIN" prune --older-than 30 --repo "$T/not-here/../not-here" >/dev/null 2>&1; assert_eq 0 "$?" "a repo path that does not exist is just no match"
mkdir -p "$T/repos-real"; ln -s "$T/repos-real" "$T/repos-link"
mkx z-new 40 unsaved "$T/repos-real"
"$BIN" prune --older-than 30 --repo "$T/repos-link" >/dev/null 2>&1
assert_eq no "$(exists z-new)" "--repo compares resolved paths"
"$BIN" prune --older-than 30 --repo >/dev/null 2>&1; assert_eq 2 "$?" "--repo needs a value"
"$BIN" prune --repo /x >/dev/null 2>&1; assert_eq 2 "$?" "prune still needs --older-than"
"$BIN" prune --older-than 30 --dry-run extra >/dev/null 2>&1; assert_eq 2 "$?" "prune stays strict about extra words"
"$BIN" prune --dry-run --older-than 30 >/dev/null 2>&1; assert_eq 0 "$?" "prune takes its options in any order"
assert_eq yes "$(exists b-new)" "dry run in any order still deletes nothing"
"$BIN" prune --older-than 30 >/dev/null 2>&1
assert_eq "nonono" "$(exists b-new)$(exists c-unknown)$(exists f-legacy-b)" "prune without --repo deletes by age whatever the class or repo"

# --- list: states, --repo, --needs-look, summary
newhome
mkdir -p "$T/repos/a" "$T/repos/b"
mkknown l-soon 1 leftovers "$T/repos/a"
mkknown l-ao-old 5 agent-open "$T/repos/b"
mkknown l-ao-quiet 0 agent-open "$T/repos/a"
mkx l-look 5 unsaved "$T/repos/b"
mkx l-norecord 5 leftovers "$T/repos/b"
mkdir -p "$R/l-unknown"; echo w > "$R/l-unknown/f"
out=$("$BIN" list 2>&1)
assert_contains "$out" "l-soon	settled at the next tidy	" "a leftovers copy whose record, repo and base are known: settled at the next tidy"
assert_contains "$out" "l-ao-old	settled at the next tidy	" "an agent-open copy 24 hours after its check: settled at the next tidy"
assert_contains "$out" "l-ao-quiet	rechecked at the next tidy	" "a young agent-open copy: rechecked at the next tidy"
assert_contains "$out" "l-look	needs a look	" "an unsaved copy: needs a look"
assert_contains "$out" "l-norecord	needs a look	" "a copy whose record is not there: needs a look, whatever its note says"
assert_contains "$out" "l-unknown	age unknown	" "no usable age: age unknown"
assert_contains "$out" "kit-retained: 6 retained, " "list summary counts all copies"
assert_contains "$out" "; 3 need a look (" "list summary counts the copies that need a look"
assert_contains "$out" " of work that could not be saved as a patch)" "list summary says what that means"
out=$("$BIN" list --repo "$T/repos/a" 2>&1)
assert_contains "$out" "l-soon" "list --repo shows that repo's copies"
assert_eq "" "$(printf '%s\n' "$out" | grep 'l-look\|l-unknown')" "list --repo hides other repos and unknown repos"
out=$("$BIN" list --needs-look 2>&1)
assert_eq "" "$(printf '%s\n' "$out" | grep 'l-soon\|l-ao-quiet\|l-ao-old')" "list --needs-look hides what the tidy handles by itself"
assert_contains "$out" "l-look" "list --needs-look shows what needs a look"
"$BIN" list --bogus >/dev/null 2>&1; assert_eq 2 "$?" "list rejects an unknown option"
"$BIN" list --repo >/dev/null 2>&1; assert_eq 2 "$?" "list --repo needs a value"

# --- retained_days is gone: kit-profile treats it like any unknown key (set refuses it, validate ignores it)
newhome
PROFILE="$ROOT/plugins/routing-kit/bin/kit-profile"
mkdir -p "$T/home"
printf '{"version":1,"claude_plan":"pro"}\n' > "$T/home/profile.json"
"$PROFILE" set retained_days 5 >/dev/null 2>&1; assert_eq 2 "$?" "kit-profile set retained_days is refused, as for any unknown key"
"$PROFILE" set no_such_key 5 >/dev/null 2>&1; assert_eq 2 "$?" "(the same as an unknown key)"
assert_eq null "$(jq .retained_days "$T/home/profile.json")" "and nothing is stored"
jq '.retained_days = 400' "$T/home/profile.json" > "$T/p.json" && mv "$T/p.json" "$T/home/profile.json"
"$PROFILE" validate >/dev/null 2>&1; assert_eq 0 "$?" "a profile that still has retained_days from before validates: the key is ignored"
"$PROFILE" set owner_name Pat >/dev/null 2>&1; assert_eq 0 "$?" "another set still works"

# --- doctor: the same data as list; over 10 GB it is a problem
newhome
mkknown dd-1 5 leftovers
mkx dd-2 5 unsaved
out=$("$DOCTOR" --home-claude "$T/none" --home-codex "$T/none" --home-gemini "$T/none" --repos-root "$T/none" 2>&1)
assert_contains "$out" "kept build copies need a look: 1 (" "doctor counts what needs a look"
assert_contains "$out" "GB of work that could not be saved as a patch); kit-retained list --needs-look" "doctor's wording"
assert_eq "" "$(printf '%s\n' "$out" | grep 'over the 10 GB mark')" "under 10 GB it is not flagged as a problem"
rm -r "$R/dd-2" "$R/dd-2.why"
out=$("$DOCTOR" --home-claude "$T/none" --home-codex "$T/none" --home-gemini "$T/none" --repos-root "$T/none" 2>&1)
assert_eq "" "$(printf '%s\n' "$out" | grep 'build copies')" "nothing needs a look: doctor says nothing"
# size is disk in use: a file that is 11 GB long and holds nothing (sparse) is not 11 GB of work
mkx dd-3 5 unsaved
"$PY" -I -c "f = open('$R/dd-3/sub/big', 'wb'); f.truncate(11 * 10**9)"
out=$("$DOCTOR" --home-claude "$T/none" --home-codex "$T/none" --home-gemini "$T/none" --repos-root "$T/none" 2>&1)
assert_contains "$out" "kept build copies need a look: 1 (0.0 GB" "an empty 11 GB sparse file counts as the disk it takes"
# over the mark (lowered here to 1 KB: nobody writes 10 GB in a test)
doctor_low_mark() {
  "$PY" -I - "$ROOT/plugins/routing-kit/lib" "$@" --home-claude "$T/none" --home-codex "$T/none" --home-gemini "$T/none" --repos-root "$T/none" <<'PYE'
import runpy, sys
sys.path.insert(0, sys.argv[1])
import tidy_policy
tidy_policy.WARN_BYTES = 1024
sys.argv = [sys.argv[1] + '/doctor.py'] + sys.argv[2:]
runpy.run_path(sys.argv[0], run_name='__main__')
PYE
}
out=$(doctor_low_mark 2>&1)
assert_contains "$out" "over the 10 GB mark" "over the mark: the wording says so"
assert_contains "$out" "tell the owner now" "and that the owner must be told now"
json=$(doctor_low_mark --json 2>&1)
assert_eq true "$(printf '%s' "$json" | jq -r '[.[] | select(.check == "retained")][0].problem')" "and the finding is flagged as a problem in the json"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
