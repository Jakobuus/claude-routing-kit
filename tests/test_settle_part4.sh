#!/bin/bash
# Independent part 4 of settle; every original case runs once.
. "$(dirname "$0")/cases/settle_setup.sh"

# ######## review 3 ##########################################################################################
LIBDIR="$ROOT/plugins/routing-kit/lib"
# settle_py HOOK -- settles the build through lib/settle.py in a Python of its own, after HOOK (Python
# source: settle, retained, os and the build's H, RUN, WT, SRC, BASE are there) stood in for one moment inside
# it; sets out and rc. For the moments no stand-in program on PATH can reach.
settle_py() {
  out=$(kit_python3 - "$LIBDIR" "$H" "$RUN" "$WT" "$SRC" "$BASE" "$1" 2>/dev/null <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import settle, quarantine, safe_fs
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

build authoritative-empty-skip
mkfifo "$WT/node_modules/new.fifo"
settle_py 'settle.workspace_files.regen_dirs = lambda *args: []'
assert_eq 10 "$rc" "staging uses the supplied empty skip list and refuses the FIFO"
assert_eq yes "$([ -p "$WT/node_modules/new.fifo" ] && echo yes || echo no)" "a supplied empty skip list keeps the whole copy"

# P5: changes inside the same skipped folder are outside the proof; replacing it is not.
build skipped-churn
settle_py '
import subprocess
real = safe_fs.tree_seals
writers = []
def seal(*args, **kwargs):
    result = real(*args, **kwargs)
    if not writers:
        # The descriptor names the copy even after its move.
        path = os.path.join(RUN, ".settling", args[1], "node_modules", "p", "i.js")
        writer = subprocess.Popen([sys.executable, "-c", "import sys; open(sys.argv[1], \"a\").write(\"late\")", path])
        writer.wait()
        writers.append(writer)
    return result
safe_fs.tree_seals = seal
real_delete = safe_fs.delete_sealed
def churn(parent, name, *args, **kwargs):
    fd = os.open(name, safe_fs.NOFOLLOW_DIR, dir_fd=parent)
    try:
        sub = os.open("node_modules", safe_fs.NOFOLLOW_DIR, dir_fd=fd)
        try:
            new = os.open("late", os.O_WRONLY | os.O_CREAT, 0o600, dir_fd=sub)
            os.close(new)
        finally:
            os.close(sub)
    finally:
        os.close(fd)
    return real_delete(parent, name, *args, **kwargs)
safe_fs.delete_sealed = churn'
assert_eq "0 deleted" "$rc $out" "writes inside a skipped folder between seals and at deletion: deleted"
for replacement in link folder; do
  for moment in proof deletion; do
    build "skipped-$replacement-$moment"
    outside=$(mktmp); echo precious > "$outside/keep"
    settle_py "
replacement = '$replacement'
outside = '$outside'
def replace(path):
    target = os.path.join(path, 'node_modules')
    os.rename(target, os.path.join(RUN, 'old-dependencies'))
    if replacement == 'link':
        os.symlink(outside, target)
    else:
        os.mkdir(target)
        open(os.path.join(target, 'keep'), 'w').write('replacement')
if '$moment' == 'proof':
    real = settle.staged_again
    def stage(*args, **kwargs):
        result = real(*args, **kwargs)
        replace(args[2])
        return result
    settle.staged_again = stage
else:
    real = safe_fs.delete_sealed
    def delete(parent, name, *args, **kwargs):
        replace(os.path.join(RUN, '.settling', name))
        return real(parent, name, *args, **kwargs)
    safe_fs.delete_sealed = delete
"
    case "$rc" in 4|11) pass ;; *) fail "replacing skipped $replacement at $moment must stop (got $rc $out)" ;; esac
    assert_eq precious "$(cat "$outside/keep")" "a replaced skipped path never follows a link"
    if [ "$moment" = proof ]; then
      assert_eq new "$(cat "$WT/new.txt")" "replacement between seals keeps the whole copy"
    else
      assert_contains "$("$SETTLE" --quarantined "$RUN")" "partial	" "replacement at deletion records a partial copy"
    fi
  done
done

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


echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
