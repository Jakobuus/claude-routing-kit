#!/bin/bash
# tests/test_settle.sh -- kit-settle RECORD COPY REPO BASE: the one operation that proves a build copy's
# work is saved in the run's patch and then deletes that very copy (lib/settle.py). Everything here goes
# through the command, as kit-tidy calls it; the end of a run (run_cleanup_checked) calls the same code and
# is tested in test_cleanup_checks.sh. Where a test has to act at a precise moment inside settle it does so
# from a stand-in `lsof` or `bash` on PATH (settle looks for a process in the copy before it takes the copy
# aside and once more after; it stages the copy again through bash). The moments no program on PATH can
# reach (a kill between two steps, a mount point) are acted in by running lib/settle.py in a Python of the
# test's own with one function stood in for (settle_py, in the review 3 part).
# Every kit home is a temp dir.
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
BIN="$ROOT/plugins/routing-kit/bin"
SETTLE="$BIN/kit-settle"
LSOF_REAL=$(command -v lsof 2>/dev/null)
export ROUTING_KIT_HOME=$(mktmp)/lib-home
. "$BIN/kit-common"
. "$ROOT/plugins/routing-kit/lib/export.sh"

mk_src_repo() {
  local d
  d=$(mktmp)
  git -C "$d" init -q
  git -C "$d" config user.email you@example.com
  git -C "$d" config user.name "Test User"
  echo hello > "$d/a.txt"
  printf '%s\n' '*.log' 'node_modules/' > "$d/.gitignore"
  git -C "$d" add a.txt .gitignore
  git -C "$d" commit -q -m init
  echo "$d"
}
# build NAME -- a fresh kit home (H), source repo (SRC, at BASE) and run (RUN) whose copy (WT) holds a
# finished build: a new file, a changed file, an ignored log, a dependency folder; build.patch is made.
build() {
  H=$(mktmp); export ROUTING_KIT_HOME="$H"; KIT_HOME="$H"
  SRC=$(mk_src_repo); BASE=$(git -C "$SRC" rev-parse HEAD)
  RUN=$(run_export "$SRC" "$1") || { fail "fixture $1: export"; return 1; }
  WT="$RUN/wt"
  echo new > "$WT/new.txt"; echo changed >> "$WT/a.txt"; echo notes > "$WT/debug.log"
  mkdir -p "$WT/node_modules/p"; echo js > "$WT/node_modules/p/i.js"
  patch_it
}
patch_it() { run_build_patch_fresh "$WT" "$SRC" "$BASE" 2>/dev/null || fail "fixture: build.patch"; }
# settle ARGS... -- runs kit-settle; sets out (its standard output) and rc
settle() { out=$("$SETTLE" "$@" 2>/dev/null); rc=$?; [ -z "${SETTLE_TEST_SHOW:-}" ] || echo "    [$rc] $out" >&2; }
# tree DIR -- one digest of everything in DIR: names, kinds, modes, sizes, times and file contents
tree() {
  ( cd "$1" 2>/dev/null && { find . -print0 | sort -z | test_stat_listing
    find . -type f -print0 | sort -z | xargs -0 shasum; } ) 2>&1 | shasum | cut -d' ' -f1
}
gone() { [ ! -e "$1" ] && [ ! -L "$1" ] && echo yes || echo no; }
quarantine_empty() { [ ! -e "$(dirname "$1")/.settling" ] && echo yes || echo no; }
commit_in() { git -C "$1" -c user.name=a -c user.email=a@b commit -q -m "$2"; }
# wait_sleep PID -- returns once the process PID has become `sleep` (the subshell that starts it has
# changed folder or opened its file, and exec'd), however loaded the machine is
wait_sleep() { local n=0; while [ "$(ps -o comm= -p "$1" 2>/dev/null | sed 's|.*/||')" != sleep ] && [ $n -lt 600 ]; do sleep 0.05; n=$((n + 1)); done; }

# unsaved_case NAME WHY-CONTAINS MSG -- the copy in WT was just made unsaved; settle must say so and change nothing
unsaved_case() {
  local before after
  before=$(tree "$WT")
  settle "$RUN" "$WT" "$SRC" "$BASE"
  after=$(tree "$WT")
  assert_eq 10 "$rc" "$1: exit 10"
  case "$out" in "unsaved: "*"$2"*) pass ;; *) fail "$1: one line, unsaved: ...$2... (got [$out])" ;; esac
  assert_eq 1 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "$1: exactly one line"
  assert_eq "$before" "$after" "$1: the copy is back where it was, byte for byte (names, modes, sizes, times, contents)"
  assert_eq "yes" "$(quarantine_empty "$WT")" "$1: nothing is left in quarantine"
  assert_eq "no" "$([ -e "$RUN/leftovers" ] || [ -e "$RUN/leftovers.txt" ] && echo yes || echo no)" "$1: no leftovers are saved for a copy that stays"
}

# No lsof on PATH or at the historical macOS fallback: the copy must stay.
# Mask availability, not its answer, so this also runs on machines with lsof installed.
d=$(mktmp); mkdir "$d/copy"; echo keep > "$d/copy/work"
out=$(kit_python3 - "$ROOT/plugins/routing-kit/lib" "$d" <<'PYNO'
import os, sys
sys.path.insert(0, sys.argv[1])
import settle
os.environ['PATH'] = ''
access = os.access
os.access = lambda path, mode: False if path == '/usr/sbin/lsof' else access(path, mode)
sys.exit(settle.main(['settle', sys.argv[2], sys.argv[2], sys.argv[2] + '/copy', '', 'HEAD']))
PYNO
); rc=$?
assert_eq 4 "$rc" "no lsof on the machine: settle answers error"
assert_contains "$out" "error: lsof is not available" "no lsof: the reason says so"
assert_eq keep "$(cat "$d/copy/work")" "no lsof: the copy is untouched"
assert_eq copy "$(ls -A "$d")" "no lsof: nothing was moved or saved"
if [ -z "$LSOF_REAL" ]; then
  echo "SKIP: no lsof on PATH; settle tests needing real process checks did not run" >&2
  echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
  [ "$FAIL_COUNT" = 0 ]; exit $?
fi

# === a clean build: deleted, its leftovers saved ===========================================================
build clean
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "a clean build: one line, deleted, exit 0"
assert_eq "yes" "$(gone "$WT")" "a clean build: the copy is gone"
assert_eq "notes" "$(cat "$RUN/leftovers/debug.log" 2>/dev/null)" "a clean build: the ignored log is saved into the record first"
assert_eq "no" "$([ -e "$RUN/leftovers/node_modules" ] && echo yes || echo no)" "a clean build: the dependency folder is not saved"
assert_contains "$(cat "$RUN/leftovers.txt")" "1 files saved" "a clean build: leftovers.txt lists what was saved"
assert_eq "yes" "$(quarantine_empty "$WT")" "a clean build: no quarantine folder is left"
assert_eq "" "$(ls -A "$H" | grep -v '^runs$' | grep -v '^scratch$')" "a clean build: nothing of settle's is left in the kit home"
assert_eq "" "$(ls -A "$H/scratch" 2>/dev/null)" "a clean build: no staging scratch is left"
assert_contains "$(cat "$RUN/build.patch")" "+new" "a clean build: build.patch is as it was"
# the same answer when nothing changed at all (a checked "no changes" result)
build nochange; rm "$WT/new.txt" "$WT/debug.log"; git -C "$WT" checkout -q -- a.txt; patch_it
assert_eq "0" "$(wc -c < "$RUN/build.patch" | tr -d ' ')" "(fixture) an untouched copy has an empty patch"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "an empty patch and an untouched copy: deleted"

# === the copy can be anywhere: a kept copy in retained/, a folder elsewhere ==================================
build kept
mkdir -p "$H/retained"; mv "$WT" "$H/retained/kept-copy"; echo 'why=test' > "$H/retained/kept-copy.why"
settle "$RUN" "$H/retained/kept-copy" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "a copy kept in retained/: deleted"
assert_eq "yes" "$(gone "$H/retained/kept-copy")" "a copy kept in retained/: gone"
assert_eq "notes" "$(cat "$RUN/leftovers/debug.log" 2>/dev/null)" "a copy kept in retained/: its leftovers go into the run's record"
assert_eq "why=test" "$(cat "$H/retained/kept-copy.why")" "settle leaves the .why note to its caller"
assert_eq "kept-copy.why" "$(ls -A "$H/retained")" "nothing else is left in retained/"
build elsewhere
other=$(mktmp); mv "$WT" "$other/some name"
settle "$RUN" "$other/some name" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "a copy at a path outside the kit home (with a space in it): deleted"
assert_eq "" "$(ls -A "$other")" "... and nothing is left where it was"
# relative paths and a trailing slash name the same copy
build relative
settle "$(cd "$RUN" && echo "$RUN/../$(basename "$RUN")")" "$WT/" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "a path with .. in it and a trailing slash: deleted"

# === the work is not in the patch: unsaved, and the copy is back exactly as it was ===========================
build edited; echo late >> "$WT/a.txt"
unsaved_case "a tracked file edited after the patch" "no longer matches build.patch"
build edited-same-time; printf 'hello\nCHANGED\n' > "$WT/a.txt"; touch -r "$WT/new.txt" "$WT/a.txt"
unsaved_case "a tracked file overwritten with the same size and an old time" "no longer matches build.patch"
build added; echo late > "$WT/late.txt"
unsaved_case "an untracked file written after the patch" "no longer matches build.patch"
build removed; rm "$WT/new.txt"
unsaved_case "a file deleted after the patch" "no longer matches build.patch"
build mode; chmod +x "$WT/new.txt"
unsaved_case "a mode changed after the patch" "no longer matches build.patch"

# --- the copy's own .git: a commit outside HEAD's history, a stash ------------------------------------------
build other-branch
git -C "$WT" checkout -q -- a.txt; rm "$WT/new.txt" "$WT/debug.log"   # the working tree is the base again
git -C "$WT" checkout -q -b parked; echo parked > "$WT/parked.txt"; git -C "$WT" add parked.txt; commit_in "$WT" parked
git -C "$WT" checkout -q -; patch_it
assert_eq "0" "$(wc -c < "$RUN/build.patch" | tr -d ' ')" "(fixture) working tree at the base: the patch is empty"
unsaved_case "a commit on another branch, working tree at the base" "outside the history of HEAD"
build existing-branch
git -C "$WT" checkout -q -- a.txt; rm "$WT/new.txt" "$WT/debug.log"
echo work > "$WT/w.txt"; git -C "$WT" add w.txt; commit_in "$WT" work
git -C "$WT" checkout -q --detach "$BASE"; patch_it
unsaved_case "a commit on the export's own branch, HEAD detached at the base (no new ref name)" "outside the history of HEAD"
build tag
git -C "$WT" checkout -q -- a.txt; rm "$WT/new.txt"
echo work > "$WT/w.txt"; git -C "$WT" add w.txt; commit_in "$WT" work; parked=$(git -C "$WT" rev-parse HEAD)
git -C "$WT" reset -q --hard "$BASE"; git -C "$WT" update-ref refs/weird/place "$parked"; patch_it
unsaved_case "a commit only a ref outside refs/heads holds" "outside the history of HEAD"
build stash
echo stashed-work >> "$WT/a.txt"; git -C "$WT" -c user.name=a -c user.email=a@b stash push -q; echo changed >> "$WT/a.txt"; patch_it
unsaved_case "work in a stash" "refs/stash"
build gitfile
mv "$WT/.git" "$WT/.git.real"; echo "gitdir: $SRC/.git" > "$WT/.git"
unsaved_case "a .git that became a gitfile pointing elsewhere" ""
build commondir
echo "$SRC/.git" > "$WT/.git/commondir"
unsaved_case "a .git that gained a commondir file" ".git cannot be read"
# a commit on the branch the agent worked on is fine: what it holds is in the working tree, and the commits
# themselves are saved as a bundle (review 3, finding 1, below)
build own-branch
git -C "$WT" add new.txt a.txt; commit_in "$WT" "the agent committed its work"; echo more >> "$WT/new.txt"; patch_it
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "commits on the current branch, working tree matching the patch: deleted"
# so is a new branch name that holds no commit of its own
build empty-branch; git -C "$WT" branch alt; git -C "$WT" tag v0
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "a new branch and a tag at HEAD hold no work: deleted"
# nothing in the copy's .git config is run while it is read (a partial clone would fetch a missing commit
# from a "remote" that is a command)
build git-config
mark="$H/ran-a-command"; printf '#!/bin/sh\ntouch "%s"\n' "$mark" > "$H/planted"; chmod +x "$H/planted"
echo 1111111111111111111111111111111111111111 > "$WT/.git/refs/heads/ghost"
cat >> "$WT/.git/config" <<CFG
[extensions]
	partialClone = origin
[remote "origin"]
	url = ext::$H/planted
	promisor = true
	uploadpack = $H/planted
[core]
	fsmonitor = $H/planted
	hooksPath = $H
[protocol "ext"]
	allow = always
CFG
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq 10 "$rc" "a ref to a commit that is not there, in a .git set up to fetch it by running a command: unsaved"
assert_eq "no" "$([ -e "$mark" ] && echo yes || echo no)" "... and no command from the copy's .git config was run"

# --- build.patch itself ---------------------------------------------------------------------------------------
build nopatch; rm "$RUN/build.patch"
unsaved_case "build.patch missing" "no build.patch saved"
build truncated; head -c 60 "$RUN/build.patch" > "$RUN/p"; mv "$RUN/p" "$RUN/build.patch"
unsaved_case "build.patch truncated" ""
build cut-at-a-file-boundary
kit_python3 - "$RUN/build.patch" <<'PY'
import sys
text = open(sys.argv[1]).read()
open(sys.argv[1], 'w').write('diff --git' + text.split('diff --git')[1])   # a whole, valid patch for the first file only
PY
unsaved_case "build.patch cut after a complete file (still a valid patch)" "no longer matches build.patch"
build badpatch; sed 's/^ hello$/ not hello/' "$RUN/build.patch" > "$RUN/p"; mv "$RUN/p" "$RUN/build.patch"
unsaved_case "build.patch that does not apply to the base" "does not apply to the base commit"
build linkpatch; mv "$RUN/build.patch" "$H/real.patch"; ln -s "$H/real.patch" "$RUN/build.patch"
unsaved_case "build.patch that is a link" "not a plain file"
build emptied; : > "$RUN/build.patch"
unsaved_case "build.patch emptied (\"no changes\") while the copy holds work" "no longer matches build.patch"
build norecord
settle "$RUN/nope" "$WT" "$SRC" "$BASE"
assert_eq 10 "$rc" "a record folder that is not there: unsaved"
assert_eq "new" "$(cat "$WT/new.txt")" "... the copy is where it was"
build norepo
settle "$RUN" "$WT" "$H/not-a-repo" "$BASE"; assert_eq "10 new" "$rc $(cat "$WT/new.txt")" "a repo that is not there: unsaved, copy in place"
settle "$RUN" "$WT" "$SRC" "not-a-commit"; assert_eq "10 new" "$rc $(cat "$WT/new.txt")" "a base that is no commit id: unsaved, copy in place"
settle "$RUN" "$WT" "$SRC" "0000000000000000000000000000000000000000"; assert_eq "10 new" "$rc $(cat "$WT/new.txt")" "a base the repo does not have: unsaved, copy in place"
# the patch is changed while the copy is being checked (after it was read, before the copy is deleted):
# a stand-in bash, which settle uses to stage the copy again, appends to it
build patch-changes-late
shim=$(mktmp); printf '#!/bin/bash\necho "# added later" >> "%s/build.patch"\nexec /bin/bash "$@"\n' "$RUN" > "$shim/bash"; chmod +x "$shim/bash"
before=$(tree "$WT")
out=$(PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
assert_eq 10 "$rc" "build.patch changed while the copy was checked: unsaved"
assert_contains "$out" "build.patch changed while the copy was being checked" "... and the line says so"
assert_eq "$before" "$(tree "$WT")" "... the copy is back, byte for byte"

# === what the repo's own files are comes from the base commit ==================================================
build forged-list
printf './a.txt\0./.gitignore\0./debug.log\0' > "$RUN/export-files"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "the ignored log named in an export-files list in the record: still deleted"
assert_eq "notes" "$(cat "$RUN/leftovers/debug.log" 2>/dev/null)" "... and the log is saved: a list in the record hides nothing"

# === leftovers that cannot be saved keep the copy ===============================================================
build nosave; ln -s "$H" "$RUN/leftovers"
before=$(tree "$WT")
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq 4 "$rc" "leftovers cannot be saved (a link at leftovers): exit 4"
case "$out" in "error: "*"leftover files could not be saved"*) pass ;; *) fail "leftovers cannot be saved: the line says so (got [$out])" ;; esac
assert_eq "$before" "$(tree "$WT")" "leftovers cannot be saved: the copy is back, byte for byte"
build unreadable-log; echo secret > "$WT/locked.log"; chmod 000 "$WT/locked.log"
settle "$RUN" "$WT" "$SRC" "$BASE"; chmod 644 "$WT/locked.log" 2>/dev/null
assert_eq "10 secret" "$rc $(cat "$WT/locked.log" 2>/dev/null)" "an ignored log that cannot be read: the copy cannot be shown to be saved, and is not deleted"

# === deleting: nothing outside the copy is changed, read-only folders inside it go =============================
build hardlink
store=$(mktmp); echo store > "$store/pkg.js"; chmod 444 "$store/pkg.js"
ln "$store/pkg.js" "$WT/node_modules/p/linked.js"
mkdir -p "$WT/node_modules/ro/deep"; echo x > "$WT/node_modules/ro/deep/f"; chmod 000 "$WT/node_modules/ro/deep/f"
chmod 555 "$WT/node_modules/ro/deep"; chmod 500 "$WT/node_modules/ro"
outside=$(mktmp); echo precious > "$outside/keep.txt"; chmod 600 "$outside/keep.txt"
ln -s "$outside" "$WT/node_modules/link-out"; ln -s "$outside/keep.txt" "$WT/node_modules/link-file"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "hard links, read-only folders and links out of the copy under node_modules: deleted"
assert_eq "yes" "$(gone "$WT")" "... the copy is gone, read-only folders included"
assert_eq "444 store" "$(test_mode "$store/pkg.js") $(cat "$store/pkg.js")" "a file hard-linked into the copy keeps its mode and content outside it"
assert_eq "600 precious" "$(test_mode "$outside/keep.txt") $(cat "$outside/keep.txt")" "a link out of the copy is removed, never followed"
if command -v chflags >/dev/null 2>&1; then
  # a file that cannot be deleted: the work is saved, what is left waits in quarantine as partial. Nothing
  # finishes that deletion by itself, not even once the file could be deleted (review 3, finding 4)
  build stuck; chflags uchg "$WT/node_modules/p/i.js"
  settle "$RUN" "$WT" "$SRC" "$BASE"
  assert_eq 4 "$rc" "a file that cannot be deleted: exit 4"
  case "$out" in "error: its work is saved, but deleting it did not finish"*"$RUN/.settling/wt."*) pass ;; *) fail "a file that cannot be deleted: the line says the work is saved and where the rest is (got [$out])" ;; esac
  assert_eq "yes" "$(gone "$WT")" "... nothing is put back under the old name (it is no longer whole)"
  listing=$("$SETTLE" --quarantined "$RUN")
  assert_contains "$listing" "partial	$RUN/.settling/wt." "... --quarantined lists it as partial"
  assert_contains "$listing" "	$WT	$RUN	" "... with where it was and its record"
  chflags nouchg "$RUN"/.settling/wt.*/node_modules/p/i.js
  listing=$("$SETTLE" --recover "$RUN"); assert_eq 0 "$?" "--recover: exit 0"
  assert_contains "$listing" "partial	$RUN/.settling/wt." "--recover does not finish the deletion: it is still listed"
  assert_eq "js" "$(cat "$RUN"/.settling/wt.*/node_modules/p/i.js 2>/dev/null)" "... and what was left is still there"
fi

# === busy: a process in the copy ================================================================================
build busy-cwd
( cd "$WT/node_modules/p" && exec sleep 60 ) & holder=$!
wait_sleep $holder; before=$(tree "$WT")
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq 11 "$rc" "a process with its working folder in the copy: exit 11"
case "$out" in "busy: a process still has its working directory or an open file in it: sleep pid $holder") pass ;; *) fail "busy: the line names the process (got [$out])" ;; esac
assert_eq "$before" "$(tree "$WT")" "busy: the copy is untouched"
{ kill $holder; wait $holder; } 2>/dev/null
( exec sleep 60 < "$WT/debug.log" ) & holder=$!
wait_sleep $holder
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq 11 "$rc" "a process with a file of the copy open: exit 11"
{ kill $holder; wait $holder; } 2>/dev/null
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "once the process is gone the same copy settles"
# a process that gets in between the first look and the move is seen by the second look: back, busy
build busy-late
shim=$(mktmp)
cat > "$shim/lsof" <<SHIM
#!/bin/bash
if [ ! -e "$H/entered" ]; then
  : > "$H/entered"
  ( cd "$WT" && : > "$H/inside" && exec sleep 60 ) >/dev/null 2>&1 &
  echo \$! > "$H/late.pid"
  while [ ! -e "$H/inside" ]; do sleep 0.05; done
  exit 1
fi
exec "$LSOF_REAL" "\$@"
SHIM
chmod +x "$shim/lsof"
out=$(PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
assert_eq 11 "$rc" "a process that entered after the first look: busy all the same"
assert_eq "new yes" "$(cat "$WT/new.txt" 2>/dev/null) $(quarantine_empty "$WT")" "... and the copy is back under its name"
kill "$(cat "$H/late.pid")" 2>/dev/null
# lsof that cannot answer is not "nobody is there"
build lsof-fails
printf '#!/bin/bash\necho "lsof: something went wrong" >&2\nexit 1\n' > "$shim/lsof"
out=$(PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
assert_eq 4 "$rc" "lsof reports a problem: exit 4, not deleted"
case "$out" in "error: lsof failed"*) pass ;; *) fail "lsof reports a problem: the line says so (got [$out])" ;; esac
assert_eq "new" "$(cat "$WT/new.txt" 2>/dev/null)" "lsof reports a problem: the copy is where it was"
printf '#!/bin/bash\necho "usage: lsof"\nexit 1\n' > "$shim/lsof"
out=$(PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
assert_eq "4 new" "$rc $(cat "$WT/new.txt" 2>/dev/null)" "lsof prints something that is not its table: exit 4, the copy is where it was"
# the real lsof, on a folder with nothing open in it and an unreadable folder inside: not "idle"
build lsof-blind; mkdir "$WT/node_modules/closed"; chmod 000 "$WT/node_modules/closed"
settle "$RUN" "$WT" "$SRC" "$BASE"; chmod 755 "$WT/node_modules/closed" 2>/dev/null
assert_eq 4 "$rc" "a folder lsof cannot look into: exit 4 (a file open in there would not show)"
assert_eq "new" "$(cat "$WT/new.txt" 2>/dev/null)" "... the copy is where it was"
# (what else is not an answer of lsof's, a warning about some other place included: review 3, finding 9, below)

# === the folder that is deleted is the folder that was judged ===================================================
# swapped before the call: the caller looked at one folder, another is there now
build swapped-before
mv "$WT" "$H/the-real-copy"; mkdir "$WT"; echo precious > "$WT/keep.txt"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq 10 "$rc" "another folder under the copy's name: unsaved"
assert_eq "precious" "$(cat "$WT/keep.txt" 2>/dev/null)" "... and the folder that is there is not deleted"
# swapped after settle took the copy aside: what then sits under the old name is not touched
# squat_shim -- sets shim to a folder with a stand-in lsof that, at settle's second look (the copy is aside),
# puts a new folder under the copy's old name
squat_shim() {
  shim=$(mktmp)
  cat > "$shim/lsof" <<SHIM
#!/bin/bash
case "\$*" in */.settling/*) [ -e "$WT" ] || { mkdir "$WT" && echo precious > "$WT/keep.txt"; } ;; esac
exec "$LSOF_REAL" "\$@"
SHIM
  chmod +x "$shim/lsof"
}
build swapped-during; squat_shim
out=$(PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
assert_eq "0 deleted" "$rc $out" "a folder appears under the old name while the copy is aside: the copy itself is settled and deleted"
assert_eq "precious" "$(cat "$WT/keep.txt" 2>/dev/null)" "... and the newcomer is not touched"
assert_eq "notes" "$(cat "$RUN/leftovers/debug.log" 2>/dev/null)" "... the leftovers saved are the real copy's"
# the same, but the copy is not saved: it cannot go back under a taken name, so it stays in quarantine, reported
build squatter; squat_shim; echo late >> "$WT/a.txt"; want=$(tree "$WT")
out=$(PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
assert_eq 4 "$rc" "an unsaved copy whose old name was taken meanwhile: exit 4"
case "$out" in "error: the copy no longer matches build.patch"*"so the copy is in $RUN/.settling/wt."*) pass ;; *) fail "old name taken: the line gives the reason and the folder that holds the copy (got [$out])" ;; esac
held=$(ls -d "$RUN"/.settling/wt.* 2>/dev/null | grep -v '\.json$' | head -1)
assert_eq "$want" "$(tree "$held")" "old name taken: the copy is whole in quarantine"
assert_eq "precious" "$(cat "$WT/keep.txt" 2>/dev/null)" "old name taken: the newcomer is not touched"
listing=$("$SETTLE" --recover "$RUN")
assert_contains "$listing" "stranded	$held	$WT	$RUN	" "old name taken: --recover lists it as stranded and leaves it"
assert_contains "$listing" "its old name is taken" "... and says why"
rm -r "$WT"
listing=$("$SETTLE" --recover "$RUN"); assert_eq "" "$listing" "once the name is free --recover puts the copy back"
assert_eq "$want yes" "$(tree "$WT") $(quarantine_empty "$WT")" "... byte for byte, and the quarantine folder is gone"
# a link where the copy should be is never followed
build linked; mv "$WT" "$H/real"; ln -s "$H/real" "$WT"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "4 new" "$rc $(cat "$H/real/new.txt")" "a link under the copy's name: exit 4, what it points to is untouched"
build missing; mv "$WT" "$H/away"
settle "$RUN" "$WT" "$SRC" "$BASE"
case "$rc $out" in "4 error: no copy at $WT"*) pass ;; *) fail "no copy at the path: error (got [$rc $out])" ;; esac
# a link where the quarantine folder would be is refused before anything moves
build q-link; mkdir "$H/elsewhere"; ln -s "$H/elsewhere" "$RUN/.settling"; before=$(tree "$WT")
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "4 $before" "$rc $(tree "$WT")" "a link where the quarantine folder would be: exit 4, the copy is untouched"
assert_eq "" "$(ls -A "$H/elsewhere")" "... and nothing was put through the link"

# === a settle that is killed: the copy is in quarantine with its record; nothing treats it as garbage ============
# start_paused -- starts kit-settle on the build, with a stand-in lsof that says so and waits at settle's
# second look (the copy is aside), and returns when it is there; sets spid
start_paused() {
  local n=0
  shim=$(mktmp)
  cat > "$shim/lsof" <<SHIM
#!/bin/bash
case "\$*" in */.settling/*) echo \$\$ > "$H/paused.pid"; exec sleep 600 ;; esac
exec "$LSOF_REAL" "\$@"
SHIM
  chmod +x "$shim/lsof"
  PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" > "$H/settle.out" 2>/dev/null & spid=$!
  while [ ! -s "$H/paused.pid" ] && [ $n -lt 1200 ]; do sleep 0.05; n=$((n + 1)); done
  [ -s "$H/paused.pid" ] || fail "(fixture) settle did not reach its second look"
}
build killed; want=$(tree "$WT")
start_paused
assert_eq "yes" "$(gone "$WT")" "while settle works, the copy is not under its old name"
listing=$("$SETTLE" --quarantined "$RUN")
assert_contains "$listing" "settling	$RUN/.settling/wt." "a live settle's copy is listed as settling"
"$SETTLE" --recover "$RUN" >/dev/null
assert_eq "yes" "$(gone "$WT")" "--recover leaves a copy a live settle holds alone"
kill -KILL "$spid" 2>/dev/null; wait "$spid" 2>/dev/null; kill "$(cat "$H/paused.pid")" 2>/dev/null
held=$(ls -d "$RUN"/.settling/wt.* 2>/dev/null | grep -v '\.json$' | head -1)
assert_eq "$want" "$(tree "$held")" "after the kill the copy is whole in quarantine: nothing was deleted"
assert_eq "yes" "$([ -s "$held.json" ] && echo yes || echo no)" "... with the record of what it is beside it"
listing=$("$SETTLE" --quarantined "$RUN"); code=$?
assert_eq 0 "$code" "--quarantined: exit 0"
assert_contains "$listing" "stranded	$held	$WT	$RUN	" "--quarantined reports the copy: state, where it is, where it was, its record"
assert_eq "$want" "$(tree "$held")" "--quarantined only reads"
assert_contains "$("$SETTLE" --quarantined)" "stranded	$held	" "--quarantined without a folder looks in every run folder of the kit home"
# the next settle of the same copy puts it back and settles it properly
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "the next settle puts the stranded copy back and settles it"
assert_eq "notes yes" "$(cat "$RUN/leftovers/debug.log" 2>/dev/null) $(quarantine_empty "$WT")" "... leftovers saved, quarantine gone"
# ... and when its work is not saved, back it goes and stays
build killed-unsaved; echo late >> "$WT/a.txt"; want=$(tree "$WT"); start_paused
kill -KILL "$spid" 2>/dev/null; wait "$spid" 2>/dev/null; kill "$(cat "$H/paused.pid")" 2>/dev/null
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "10 $want" "$rc $(tree "$WT")" "a stranded copy that is not saved: the next settle puts it back and says unsaved"
# --recover alone puts a stranded copy back; so does the start of the next build (run_sweep_stale)
build killed-recover; want=$(tree "$WT"); start_paused
kill -KILL "$spid" 2>/dev/null; wait "$spid" 2>/dev/null; kill "$(cat "$H/paused.pid")" 2>/dev/null
listing=$("$SETTLE" --recover); assert_eq "0 " "$? $listing" "--recover (whole kit home) puts it back and has nothing left to list"
assert_eq "$want yes" "$(tree "$WT") $(quarantine_empty "$WT")" "... the copy is back byte for byte"
build killed-sweep; want=$(tree "$WT"); start_paused
kill -KILL "$spid" 2>/dev/null; wait "$spid" 2>/dev/null; kill "$(cat "$H/paused.pid")" 2>/dev/null
run_sweep_stale
assert_eq "$want" "$(tree "$WT")" "the next build's sweep puts a stranded copy back in its run folder"
# settle's own scratch folder in the kit home, left by a settle that was killed, goes with the next build's
# sweep once it is a day old
mkdir -p "$H/settle-abcd1234/verify" "$H/settle-wxyz9876"; touch -t 200001010000 "$H/settle-abcd1234"
run_sweep_stale
assert_eq "no yes" "$([ -e "$H/settle-abcd1234" ] && echo yes || echo no) $([ -e "$H/settle-wxyz9876" ] && echo yes || echo no)" "the sweep removes a day-old settle scratch folder and leaves a fresh one"
# a copy stranded in retained/ is found too
build killed-retained; mkdir -p "$H/retained"; mv "$WT" "$H/retained/kc"; WT="$H/retained/kc"; want=$(tree "$WT"); start_paused
kill -KILL "$spid" 2>/dev/null; wait "$spid" 2>/dev/null; kill "$(cat "$H/paused.pid")" 2>/dev/null
assert_contains "$("$SETTLE" --quarantined)" "stranded	$H/retained/.settling/kc." "a copy stranded next to retained copies is listed"
"$SETTLE" --recover >/dev/null; assert_eq "$want" "$(tree "$WT")" "... and put back"
# told to stop (TERM) while it works: it puts the copy back itself and says so
build stopped; want=$(tree "$WT"); start_paused
kill -TERM "$spid"; wait "$spid"; code=$?
assert_eq 4 "$code" "settle told to stop: exit 4"
case "$(cat "$H/settle.out")" in "error: stopped by signal 15"*) pass ;; *) fail "settle told to stop: the line says so (got [$(cat "$H/settle.out")])" ;; esac
assert_eq "$want yes" "$(tree "$WT") $(quarantine_empty "$WT")" "settle told to stop: the copy is back byte for byte, nothing in quarantine"
kill "$(cat "$H/paused.pid")" 2>/dev/null

# --- what recover never touches ------------------------------------------------------------------------------------
build q-unknown; mkdir -p "$RUN/.settling/stray.1.abcd/sub"; echo work > "$RUN/.settling/stray.1.abcd/sub/f"
mkdir -p "$RUN/.settling/forged.2.ef01"; echo work > "$RUN/.settling/forged.2.ef01/f"
printf '{"name": "forged", "dev": 1, "ino": 1, "at": 5, "copy": "/x", "record": "/y"}\n' > "$RUN/.settling/forged.2.ef01.json"; : > "$RUN/.settling/forged.2.ef01.proved"
mkdir -p "$RUN/.settling/big.3.2345"; kit_python3 -c 'import sys; open(sys.argv[1], "w").write("{\"name\": \"big\", \"dev\": 1, \"ino\": 1, \"pad\": \"" + "x" * 70000 + "\"}")' "$RUN/.settling/big.3.2345.json"
: > "$RUN/.settling/orphan.4.6789.json"; : > "$RUN/.settling/orphan.4.6789.proved"; : > "$RUN/.settling/.tmp.orphan.5.aaaa.json"
listing=$("$SETTLE" --recover "$RUN")
assert_contains "$listing" "unknown	$RUN/.settling/stray.1.abcd	-	-	-	no usable record" "a folder in quarantine with no record: listed as unknown"
assert_contains "$listing" "unknown	$RUN/.settling/forged.2.ef01	/x	/y	5	it is not the folder its record names" "a folder that is not the one its record names is unknown, even with a proved mark"
assert_contains "$listing" "unknown	$RUN/.settling/big.3.2345	" "a record too long to be read whole is no record"
assert_eq "work work" "$(cat "$RUN/.settling/stray.1.abcd/sub/f" "$RUN/.settling/forged.2.ef01/f" | tr '\n' ' ' | sed 's/ $//')" "--recover deletes nothing it cannot account for"
assert_eq "" "$(ls -A "$RUN/.settling" | grep orphan)" "notes of settles that are over, with no folder beside them, are cleared away"
assert_eq 3 "$(printf '%s\n' "$listing" | wc -l | tr -d ' ')" "one line for each folder, none for the notes"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "a settle next to unknown folders still works"
assert_eq "work" "$(cat "$RUN/.settling/stray.1.abcd/sub/f")" "... and leaves them alone"

# === --check: the same proof, nothing touched =====================================================================
build check; before=$(tree "$RUN")
settle --check "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 saved" "$rc $out" "--check on a clean build: saved, exit 0"
assert_eq "$before" "$(tree "$RUN")" "--check changes nothing in the record or the copy (no leftovers, no quarantine)"
echo late >> "$WT/a.txt"; before=$(tree "$RUN")
settle --check "$RUN" "$WT" "$SRC" "$BASE"
assert_eq 10 "$rc" "--check on an edited copy: exit 10"
case "$out" in "unsaved: the copy no longer matches build.patch"*) pass ;; *) fail "--check on an edited copy: unsaved (got [$out])" ;; esac
assert_eq "$before" "$(tree "$RUN")" "--check on an edited copy changes nothing either"
( cd "$WT" && exec sleep 60 ) & holder=$!; wait_sleep $holder
git -C "$WT" checkout -q -- a.txt; echo changed >> "$WT/a.txt"
settle --check "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 saved" "$rc $out" "--check does not look for processes: that is the caller's question"
{ kill $holder; wait $holder; } 2>/dev/null
settle --check "$RUN" "$RUN/nope" "$SRC" "$BASE"; assert_eq 4 "$rc" "--check without a copy: exit 4"

# === the interface: one line, one of the promised answers ==========================================================
build usage
for args in "" "$RUN" "$RUN $WT $SRC" "$RUN $WT $SRC $BASE extra" "--bogus $RUN $WT $SRC $BASE" "--check $RUN $WT $SRC"; do
  $SETTLE $args >/dev/null 2>&1; assert_eq 2 "$?" "bad usage exits 2: [$args]"
done
assert_eq "new" "$(cat "$WT/new.txt")" "bad usage touches nothing"
out=$(KIT_TEST_NO_PYTHON3=1 "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
assert_eq "4 error: python3 is not available, so the copy was not looked at" "$rc $out" "without python3: still one of the promised answers, nothing touched"
assert_eq 0 "$("$SETTLE" --quarantined "$H/no-such-folder" | wc -l | tr -d ' ')" "--quarantined on a folder that is not there lists nothing"
# a kit home that is not there: no scratch folder can be made, so nothing is deleted
out=$(ROUTING_KIT_HOME="$H/no-such-home" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
assert_eq "4 new yes" "$rc $(cat "$WT/new.txt" 2>/dev/null) $(quarantine_empty "$WT")" "no kit home to work in: exit 4, the copy is back"

# ######## review 3 ##########################################################################################
LIBDIR="$ROOT/plugins/routing-kit/lib"
# settle_py HOOK -- settles the build through lib/settle.py in a Python of its own, after HOOK (Python
# source: settle, retained, os and the build's H, RUN, WT, SRC, BASE are there) stood in for one moment inside
# it; sets out and rc. For the moments no stand-in program on PATH can reach.
settle_py() {
  out=$(kit_python3 - "$LIBDIR" "$H" "$RUN" "$WT" "$SRC" "$BASE" "$1" 2>/dev/null <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import retained, settle
H, RUN, WT, SRC, BASE = sys.argv[2:7]
exec(sys.argv[7])
sys.exit(settle.main(['settle', H, RUN, WT, SRC, BASE]))
PY
  ); rc=$?
  [ -z "${SETTLE_TEST_SHOW:-}" ] || echo "    [$rc] $out" >&2
}
held_copy() { ls -d "$(dirname "$WT")"/.settling/"$(basename "$WT")".* 2>/dev/null | grep -v -e '\.json$' -e '\.deleting$' -e '\.proved$' | head -1; }
# from_bundle BUNDLE -- sets got to a clone of SRC that has fetched everything BUNDLE holds (refs under
# refs/copy/, its HEAD as refs/copy-head when it has one)
from_bundle() {
  got=$(mktmp); git clone -q "$SRC" "$got/c" 2>/dev/null
  git -C "$got/c" fetch -q "$1" 'refs/*:refs/copy/*' 2>/dev/null
  git -C "$got/c" fetch -q "$1" 'HEAD:refs/copy-head' 2>/dev/null
  got="$got/c"
}

# === finding 1: work that lives only in the copy's own .git ===================================================
# a draft committed and then removed from the working tree: the patch cannot hold it, so its commits are
# saved as a bundle in the record before the copy goes
build committed-draft
echo draft-text > "$WT/draft.md"; git -C "$WT" add draft.md; commit_in "$WT" "a draft"
git -C "$WT" rm -q draft.md; commit_in "$WT" "the draft is removed again"; patch_it
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "a draft committed, then removed from the working tree: deleted"
bundle="$RUN/leftovers-commits.bundle"
assert_eq "yes" "$([ -f "$bundle" ] && [ ! -L "$bundle" ] && echo yes || echo no)" "... its commits are saved as a bundle in the record"
git -C "$SRC" bundle verify -q "$bundle" >/dev/null 2>&1; assert_eq 0 "$?" "... git bundle verify passes against the source repo"
from_bundle "$bundle"
draft=$(git -C "$got" log --all --format='%H %s' 2>/dev/null | sed -n 's/ a draft$//p' | head -1)
assert_eq "draft-text" "$(git -C "$got" show "$draft:draft.md" 2>/dev/null)" "... and fetching from it yields the draft"
assert_contains "$(cat "$RUN/leftovers.txt" 2>/dev/null)" "commits	" "... leftovers.txt lists the bundle"
assert_contains "$(cat "$RUN/leftovers.txt" 2>/dev/null)" "	leftovers-commits.bundle	2 commits" "... with its name and how many commits it holds"
assert_eq "notes" "$(cat "$RUN/leftovers/debug.log" 2>/dev/null)" "... beside the leftover files"
# commits on the agent's branch whose content is all in the working tree are saved the same way: they are
# fine because they are saved, not because nobody looked
build own-branch-bundle
git -C "$WT" add new.txt a.txt; commit_in "$WT" "the agent committed its work"; patch_it
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted yes" "$rc $out $([ -f "$RUN/leftovers-commits.bundle" ] && echo yes || echo no)" "a commit on the agent's branch: deleted, the commit saved as a bundle"
# a commit only a detached HEAD holds, and content only a tag holds (a blob no commit has)
build detached-head
git -C "$WT" checkout -q --detach; echo d > "$WT/d.md"; git -C "$WT" add d.md; commit_in "$WT" "on no branch"
git -C "$WT" tag keepsake "$(echo kept-by-a-tag | git -C "$WT" hash-object -w --stdin)"
git -C "$WT" rm -q d.md; commit_in "$WT" "gone again"; patch_it
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "commits on a detached HEAD and a blob only a tag holds: deleted"
from_bundle "$RUN/leftovers-commits.bundle"
assert_eq "d" "$(git -C "$got" show refs/copy-head~1:d.md 2>/dev/null)" "... the bundle holds the detached HEAD's commits"
assert_eq "kept-by-a-tag" "$(git -C "$got" cat-file blob refs/copy/tags/keepsake 2>/dev/null)" "... and the blob the tag held"
# no commit beyond the base: no bundle
build no-commits
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted no" "$rc $out $([ -e "$RUN/leftovers-commits.bundle" ] && echo yes || echo no)" "no commit of the copy's own: no bundle is written"
# the index: content staged and then changed or removed is in no commit and not in the working tree
build staged-removed
echo staged-text > "$WT/staged.md"; git -C "$WT" add staged.md; rm "$WT/staged.md"; patch_it
unsaved_case "a draft staged and then removed from the working tree" "staged content that is in no commit and not in the working tree (staged.md)"
build staged-changed
echo first > "$WT/staged.md"; git -C "$WT" add staged.md; echo second > "$WT/staged.md"; patch_it
unsaved_case "a draft staged and then overwritten" "staged content that is in no commit and not in the working tree (staged.md)"
build staged-over-tracked
echo first-try >> "$WT/a.txt"; git -C "$WT" add a.txt; git -C "$WT" checkout -q "$BASE" -- a.txt 2>/dev/null; git -C "$WT" reset -q a.txt
echo second-try >> "$WT/a.txt"; git -C "$WT" add a.txt; printf 'hello\nchanged\n' > "$WT/a.txt"; patch_it
unsaved_case "a tracked file staged in one form and left in another" "staged content that is in no commit and not in the working tree (a.txt)"
# what is staged and still in the working tree (or in HEAD) is in the patch: fine
build staged-same
git -C "$WT" add new.txt a.txt; ln -s a.txt "$WT/link"; git -C "$WT" add link; git -C "$WT" add -N debug.log 2>/dev/null; patch_it
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "content that is staged and still in the working tree (a file, a link, an intent-to-add): deleted"
# an index that cannot be read shows nothing
build index-broken; echo garbage > "$WT/.git/index"
unsaved_case "an index that cannot be read" ".git cannot be read"
# reading the copy's own .git never stalls: a pipe where its index should be, and a pipe that its config
# tells git to read, end the look (unsaved) instead of holding up the end of a run for ever
build git-pipe-index; rm "$WT/.git/index"; mkfifo "$WT/.git/index"
out=$(run_with_timeout 90 "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
case "$rc $out" in "10 unsaved: "*".git cannot be read"*) pass ;; *) fail "a pipe where the copy's index should be: unsaved, no stall (got [$rc $out])" ;; esac
assert_eq "new yes" "$(cat "$WT/new.txt" 2>/dev/null) $(quarantine_empty "$WT")" "... the copy is back where it was"
build git-pipe-include; mkfifo "$H/pipe"; printf '[include]\n\tpath = %s\n' "$H/pipe" >> "$WT/.git/config"
cat > "$H/driver.py" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import settle
settle.COPY_GIT_SECONDS = 3   # the time one question to the copy's .git may take; minutes outside this test
sys.exit(settle.main(['settle'] + sys.argv[2:]))
PY
out=$(run_with_timeout 90 "$KIT_PYTHON3_BIN" -I "$H/driver.py" "$LIBDIR" "$H" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
case "$rc $out" in "10 unsaved: "*".git cannot be read"*) pass ;; *) fail "a pipe the copy's git config includes: unsaved once the time is up, no stall (got [$rc $out])" ;; esac
assert_eq "new yes" "$(cat "$WT/new.txt" 2>/dev/null) $(quarantine_empty "$WT")" "... the copy is back where it was"
assert_eq "" "$(pgrep -f "git-dir $(dirname "$WT")" 2>/dev/null)" "... and no git is left waiting on the pipe"
# the documented rule: a commit that was reset away (only a reflog and ORIG_HEAD still know it) is history the
# agent gave up. It is not kept and not saved.
build reset-away
echo gone > "$WT/gone.md"; git -C "$WT" add gone.md; commit_in "$WT" "given up"; git -C "$WT" reset -q --hard "$BASE"
echo changed >> "$WT/a.txt"; patch_it
assert_eq "yes" "$([ -s "$WT/.git/logs/HEAD" ] && echo yes || echo no)" "(fixture) the copy has a reflog that still names the commit"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted no" "$rc $out $([ -e "$RUN/leftovers-commits.bundle" ] && echo yes || echo no)" "a commit that was reset away: deleted, nothing of it saved (the documented rule)"

# === finding 5: leftover files that do not all fit are not saved in part ========================================
build over-budget
kit_python3 -c 'import sys; open(sys.argv[1], "wb").truncate(100000001)' "$WT/checkpoint.log"
unsaved_case "an ignored file one byte over the save budget" "2 leftover files could not be saved (100.0 MB; first: checkpoint.log)"
assert_eq "" "$(ls -A "$RUN" | grep -i leftovers)" "over the budget: nothing is left in the record, not even half a save"
assert_eq "100000001" "$(wc -c < "$WT/checkpoint.log" | tr -d ' ')" "over the budget: the large file is where it was"

# === finding 6: each copy of a run has its own leftovers ========================================================
build two-copies
second="$H/retained/$(basename "$RUN")-2"; mkdir -p "$H/retained"; cp -R "$WT" "$second"
rm "$second/debug.log"; echo other > "$second/second.log"
settle "$RUN" "$WT" "$SRC" "$BASE"; first_answer="$rc $out"
settle "$RUN" "$second" "$SRC" "$BASE"
assert_eq "0 deleted 0 deleted" "$first_answer $rc $out" "two copies of one run, same patch, different logs: both deleted"
assert_eq "notes" "$(cat "$RUN/leftovers/debug.log" 2>/dev/null)" "... the first copy's log is still in the record"
assert_eq "other" "$(cat "$RUN/leftovers-2/second.log" 2>/dev/null)" "... and the second copy's log is beside it, in a folder of its own"
assert_contains "$(sed -n 2p "$RUN/leftovers.txt" 2>/dev/null)" "copy	$WT	" "... each listing names its copy: the first"
assert_contains "$(sed -n 2p "$RUN/leftovers-2.txt" 2>/dev/null)" "copy	$second	" "... and the second"
# the same copy settled again (its first settle was cut short after the save) takes its own place again
die_after_proof='
real_judge = settle.judge
def judge_and_die(*args):
    real_judge(*args)
    os._exit(9)
settle.judge = judge_and_die'
build same-copy-twice
settle_py "$die_after_proof"
assert_eq "9 notes" "$rc $(cat "$RUN/leftovers/debug.log" 2>/dev/null)" "(fixture) a settle killed after the save, before deleting"
echo more > "$(held_copy)/more.log"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "the same copy settled again: deleted"
# Across separate settles no descriptor holds this folder open. Without creation
# time an inode could have been reused, so the earlier save must be preserved.
if kit_python3 -c 'import os, sys; sys.exit(not hasattr(os.lstat("."), "st_birthtime"))'; then
  assert_eq "more notes" "$(cat "$RUN/leftovers/more.log" "$RUN/leftovers/debug.log" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')" "... its save took the place of its own earlier one"
  assert_eq "no" "$([ -e "$RUN/leftovers-2" ] || [ -e "$RUN/leftovers-2.txt" ] && echo yes || echo no)" "... and no second folder was made for it"
else
  assert_eq "more notes" "$(cat "$RUN/leftovers-2/more.log" "$RUN/leftovers-2/debug.log" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')" "without creation time: the later save is complete in its own place"
  assert_eq "notes no" "$(cat "$RUN/leftovers/debug.log") $([ -e "$RUN/leftovers/more.log" ] && echo yes || echo no)" "without creation time: the earlier save is unchanged"
fi

# === finding 4: nothing is deleted on a proof that is no longer about the copy =================================
# killed after the proof, before deleting began: the copy is whole. recover puts it back; what was edited in
# quarantine meanwhile is still there, and the next settle judges the copy as it now is
build killed-after-proof
settle_py "$die_after_proof"
held=$(held_copy)
assert_eq "9 yes" "$rc $([ -d "$held" ] && echo yes || echo no)" "(fixture) settle died after the proof, the copy in quarantine"
echo edited-in-quarantine >> "$held/a.txt"; want=$(tree "$held")
listing=$("$SETTLE" --recover "$RUN")
assert_eq "$want" "$(tree "$WT")" "killed after the proof, then edited in quarantine: --recover deletes nothing, the copy is back with the edit"
assert_eq "" "$listing" "... and nothing is left to list"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "10 $want" "$rc $(tree "$WT")" "... the next settle proves it again, and keeps it: unsaved"
# killed at the first step of deleting: nothing says the copy is whole. It is listed as partial, and nothing
# finishes the deletion by itself
build killed-deleting
settle_py '
real = retained.delete_tree
def die(parent_fd, name, *args, **kwargs):
    if name.startswith("settle-"):
        return real(parent_fd, name, *args, **kwargs)
    os._exit(9)
retained.delete_tree = die'
held=$(held_copy); echo edited-in-quarantine >> "$held/a.txt"; want=$(tree "$held")
listing=$("$SETTLE" --recover "$RUN"); code=$?
assert_eq "0 $want" "$code $(tree "$held")" "killed as deleting began, then edited: --recover deletes nothing of it"
assert_contains "$listing" "partial	$held	$WT	$RUN	" "... it is listed as partial, with where it is, where it was and its record"
assert_eq "yes" "$(gone "$WT")" "... and not put back under its name: it may not be whole"
# killed half way through deleting
build killed-half
settle_py '
real = retained.delete_tree
def half(parent_fd, name, *args, **kwargs):
    if name.startswith("settle-"):
        return real(parent_fd, name, *args, **kwargs)
    fd = os.open(name, os.O_RDONLY, dir_fd=parent_fd)
    real(fd, "node_modules")
    os._exit(9)
retained.delete_tree = half'
held=$(held_copy)
assert_eq "9 no new" "$rc $([ -e "$held/node_modules" ] && echo yes || echo no) $(cat "$held/new.txt" 2>/dev/null)" "(fixture) settle died half way through deleting"
assert_contains "$("$SETTLE" --quarantined "$RUN")" "partial	$held	$WT	$RUN	" "killed half way through deleting: --quarantined lists it as partial"
"$SETTLE" --recover "$RUN" >/dev/null; "$SETTLE" --recover >/dev/null; run_sweep_stale
assert_eq "new yes" "$(cat "$held/new.txt" 2>/dev/null) $(gone "$WT")" "... --recover and the next build's sweep neither finish the deletion nor put it back"
mkdir "$WT"; echo next > "$WT/f"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "new" "$(cat "$held/new.txt" 2>/dev/null)" "... nor does a settle next to it"
assert_contains "$("$SETTLE" --quarantined)" "partial	$held	" "... it stays listed until a person deals with it"
# a kept copy whose deletion was cut short: the owner's own kit-retained prune deletes what is left, by the
# age in its note like any other copy
build partial-pruned; mkdir -p "$H/retained"; mv "$WT" "$H/retained/kc"; WT="$H/retained/kc"
printf 'retained_at=%s\nfrom=%s/wt\nkeep=leftovers\nwhy=test\n' "$(($(date +%s) - 40 * 86400))" "$RUN" > "$WT.why"
settle_py '
real = retained.delete_tree
def half(parent_fd, name, *args, **kwargs):
    if name.startswith("settle-"):
        return real(parent_fd, name, *args, **kwargs)
    fd = os.open(name, os.O_RDONLY, dir_fd=parent_fd)
    real(fd, "node_modules")
    os._exit(9)
retained.delete_tree = half'
held=$(held_copy)
"$BIN/kit-retained" prune --older-than 60 >/dev/null 2>&1
assert_eq "new" "$(cat "$held/new.txt" 2>/dev/null)" "a partial kept copy younger than the days given: kit-retained prune leaves it"
pruned=$("$BIN/kit-retained" prune --older-than 30 --dry-run 2>&1)
assert_contains "$pruned" "would delete what is left of kc" "... --dry-run says what it would do"
assert_eq "new" "$(cat "$held/new.txt" 2>/dev/null)" "... and does not do it"
pruned=$("$BIN/kit-retained" prune --older-than 30 2>&1); code=$?
assert_eq "0 " "$code $(ls -A "$H/retained" | tr '\n' ' ' | sed 's/ $//')" "an old enough one: kit-retained prune deletes what is left, its note and the quarantine folder with it"
assert_contains "$pruned" "pruned what was left of kc" "... and says so"
# a file edited after the copy was staged again, before deleting: the proof is no longer about this copy
build edited-after-staging
shim=$(mktmp)
cat > "$shim/bash" <<'SHIM'
#!/bin/bash
/bin/bash "$@"; rc=$?
case "${5:-}" in */.settling/*) echo late >> "$5/a.txt" ;; esac
exit $rc
SHIM
chmod +x "$shim/bash"
out=$(PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
assert_eq 11 "$rc" "a file edited after the copy was staged again: busy (something is still writing in it)"
assert_contains "$out" "busy: something in the copy changed while it was being checked (in its top folder)" "... and the line says so, with the folder"
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq 10 "$rc" "... the next settle judges the copy as it now is: unsaved"
assert_eq "late yes" "$(tail -1 "$WT/a.txt" 2>/dev/null) $(quarantine_empty "$WT")" "... the copy is back, the late edit in it"
# ... and a file that appears when deleting has begun is not deleted: deleting stops there
build added-while-deleting
settle_py '
mark = settle.Taken.mark_deleting
def late(self):
    mark(self)
    with open(os.path.join(self.path, "node_modules", "p", "late.txt"), "w") as f:
        f.write("late\n")
settle.Taken.mark_deleting = late'
held=$(held_copy)
assert_eq 4 "$rc" "a file that appears after the last look, as deleting begins: exit 4"
assert_contains "$out" "changed after it was checked" "... the line says why deleting stopped"
assert_eq "late" "$(cat "$held/node_modules/p/late.txt" 2>/dev/null)" "... and the file is still there"
assert_contains "$("$SETTLE" --quarantined "$RUN")" "partial	$held	" "... what is left is listed as partial"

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
build mount-seen; mkdir "$WT/node_modules/mnt"; echo outside > "$WT/node_modules/mnt/data"; before=$(tree "$WT")
settle_py 'mnt = os.stat(os.path.join(WT, "node_modules", "mnt")).st_ino
retained.other_device = lambda st, top: st.st_ino == mnt'
assert_eq 10 "$rc" "a mount point inside the copy: unsaved"
assert_contains "$out" "on another file system" "... the line says why"
assert_eq "$before yes" "$(tree "$WT") $(quarantine_empty "$WT")" "... the copy is back, whole"
# ... and one that appears when deleting has begun is not entered: deleting fails, what is left is partial
build mount-late; mkdir "$WT/node_modules/mnt"; echo outside > "$WT/node_modules/mnt/data"
settle_py 'mnt = os.stat(os.path.join(WT, "node_modules", "mnt")).st_ino
mark = settle.Taken.mark_deleting
def late(self):
    mark(self)
    retained.other_device = lambda st, top: st.st_ino == mnt
settle.Taken.mark_deleting = late'
held=$(held_copy)
assert_eq 4 "$rc" "a mount point met while deleting: exit 4"
assert_contains "$out" "another file system" "... the line says why deleting stopped"
assert_eq "outside" "$(cat "$held/node_modules/mnt/data" 2>/dev/null)" "... it was not entered: what is in it is still there"
assert_contains "$("$SETTLE" --quarantined "$RUN")" "partial	$held	" "... what is left is listed as partial"
# delete_py PARENT NAME [HOOK] -- retained.delete_tree on PARENT/NAME; prints ok or the error
delete_py() {
  kit_python3 - "$LIBDIR" "$1" "$2" "${3:-}" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import retained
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
    retained.delete_tree(fd, sys.argv[3])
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
res=$(delete_py "$d" t 'real = retained.read_folder
other = os.lstat(os.path.join(sys.argv[2], "elsewhere"))
retained.read_folder = lambda fd, missing_ok=False: dict((n, other if n == "x" else s) for n, s in real(fd, missing_ok).items())')
assert_contains "$res" "failed named=0: it changed after it was checked" "a folder that is not the one that was looked at stops the deletion"
assert_eq "500 w" "$(test_mode "$d/t/x") $(cat "$d/t/x/in/f" 2>/dev/null)" "... its mode is not changed, and nothing in it is deleted"
chmod 700 "$d/t/x"
# a mount point directly below the folder being deleted, and the folder itself being one
d=$(mktmp); mkdir -p "$d/t/a" "$d/t/mnt/deep"; echo x > "$d/t/mnt/deep/f"
res=$(delete_py "$d" t 'mnt = os.stat(os.path.join(sys.argv[2], "t", "mnt")).st_ino
retained.other_device = lambda st, top: st.st_ino == mnt')
assert_contains "$res" "failed named=0: " "delete_tree stops at a folder on another file system"
assert_contains "$res" "another file system" "... and says so"
assert_eq "x" "$(cat "$d/t/mnt/deep/f" 2>/dev/null)" "... nothing in it is deleted"

# === finding 12: putting a copy back never replaces anything ====================================================
d=$(mktmp); mkdir "$d/src" "$d/empty"; echo w > "$d/src/f"; ino=$(test_inode "$d/empty")
res=$(kit_python3 - "$LIBDIR" "$d" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import settle
fd = os.open(sys.argv[2], os.O_RDONLY)
try:
    settle.rename_noreplace('src', 'empty', fd, fd)
    print('renamed')
except FileExistsError:
    print('refused')
settle.rename_noreplace('src', 'free', fd, fd)
print(sorted(os.listdir(fd)))
PY
)
assert_eq "refused
['empty', 'free']" "$res" "a rename that must not replace: refused onto an empty folder, done onto a free name"
assert_eq "$ino w" "$(test_inode "$d/empty") $(cat "$d/free/f")" "... the empty folder is the one that was there, the moved one is whole"
# an empty folder appears under the copy's old name at the very moment it is put back
build squat-empty; echo late >> "$WT/a.txt"; want=$(tree "$WT")
settle_py '
back, real_lstat = settle.Taken.put_back, settle.lstat
def squat(self):
    os.mkdir(WT)
    settle.lstat = lambda name, dir_fd: None if name == os.path.basename(WT) else real_lstat(name, dir_fd)
    return back(self)
settle.Taken.put_back = squat'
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
