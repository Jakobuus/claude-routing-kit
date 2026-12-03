#!/bin/bash
# Independent part 5 of settle; every original case runs once.
. "$(dirname "$0")/cases/settle_setup.sh"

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
assert_eq "9 notes" "$rc $(cat "$RUN/leftovers/debug.log" 2>/dev/null)" "(fixture) a settle killed after the save, before deleting: $out"
held=$(held_copy)
[ -z "$held" ] || echo more > "$held/more.log"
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
real = safe_fs.delete_sealed
def die(parent_fd, name, *args, **kwargs):
    if name.startswith("settle-"):
        return real(parent_fd, name, *args, **kwargs)
    os._exit(9)
safe_fs.delete_sealed = die'
held=$(held_copy); echo edited-in-quarantine >> "$held/a.txt"; want=$(tree "$held")
listing=$("$SETTLE" --recover "$RUN"); code=$?
assert_eq "0 $want" "$code $(tree "$held")" "killed as deleting began, then edited: --recover deletes nothing of it"
assert_contains "$listing" "partial	$held	$WT	$RUN	" "... it is listed as partial, with where it is, where it was and its record"
assert_eq "yes" "$(gone "$WT")" "... and not put back under its name: it may not be whole"
# killed half way through deleting
build killed-half
settle_py '
real = safe_fs.delete_sealed
def half(parent_fd, name, *args, **kwargs):
    if name.startswith("settle-"):
        return real(parent_fd, name, *args, **kwargs)
    fd = os.open(name, os.O_RDONLY, dir_fd=parent_fd)
    safe_fs.delete_disposable(fd, "node_modules")
    os._exit(9)
safe_fs.delete_sealed = half'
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
real = safe_fs.delete_sealed
def half(parent_fd, name, *args, **kwargs):
    if name.startswith("settle-"):
        return real(parent_fd, name, *args, **kwargs)
    fd = os.open(name, os.O_RDONLY, dir_fd=parent_fd)
    safe_fs.delete_disposable(fd, "node_modules")
    os._exit(9)
safe_fs.delete_sealed = half'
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
assert_eq 10 "$rc" "... the next settle judges the copy as it now is: unsaved; $out"
assert_eq "late yes" "$(tail -1 "$WT/a.txt" 2>/dev/null) $(quarantine_empty "$WT")" "... the copy is back, the late edit in it"
# ... and a file that appears when deleting has begun is not deleted: deleting stops there
build added-while-deleting
settle_py '
mark = quarantine.Taken.mark_deleting
def late(self):
    mark(self)
    with open(os.path.join(self.path, "late.txt"), "w") as f:
        f.write("late\n")
quarantine.Taken.mark_deleting = late'
held=$(held_copy)
assert_eq 4 "$rc" "a file that appears after the last look, as deleting begins: exit 4"
assert_contains "$out" "changed after it was checked" "... the line says why deleting stopped"
assert_eq "late" "$(cat "$held/late.txt" 2>/dev/null)" "... and the file is still there"
assert_contains "$("$SETTLE" --quarantined "$RUN")" "partial	$held	" "... what is left is listed as partial"


echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
