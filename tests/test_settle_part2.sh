#!/bin/bash
# Independent part 2 of settle; every original case runs once.
. "$(dirname "$0")/cases/settle_setup.sh"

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
settle "$RUN" "$WT" "$H/not-a-repo" "$BASE"; assert_eq "4 new" "$rc $(cat "$WT/new.txt")" "a repo that is not there: clone error, copy in place"
settle "$RUN" "$WT" "$SRC" "not-a-commit"; assert_eq "4 new" "$rc $(cat "$WT/new.txt")" "a base that is no commit id: fetch error, copy in place"
settle "$RUN" "$WT" "$SRC" "0000000000000000000000000000000000000000"; assert_eq "4 new" "$rc $(cat "$WT/new.txt")" "a base the repo does not have: fetch error, copy in place"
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


echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
