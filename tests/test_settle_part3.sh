#!/bin/bash
# Independent part 3 of settle; every original case runs once.
. "$(dirname "$0")/cases/settle_setup.sh"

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


echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
