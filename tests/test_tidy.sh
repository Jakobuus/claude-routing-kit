#!/bin/bash
# kit-tidy: the one reconciler. It looks at every kept workspace (retained/) and every run record
# (runs/), gathers the facts, asks lib/tidy_policy.py and acts. Here: the whole thing end to end in
# kit homes of its own; the policy table itself is tests/test_tidy_policy.sh.
#
# kit-tidy deletes no workspace: it runs kit-settle and reads its one line. So the tests here come in two
# kinds. Where the proof matters (a copy really is, or is not, in its patch) the copy is a real build and
# the real kit-settle runs. Where only kit-tidy's own mechanics matter (the lock, the stamp, the log) a
# stand-in answers. Either way every call of kit-settle is counted ($SETTLE_LOG).
# Runs from a copy of the plugin (so kit-scratch and kit-settle can be stand-ins).
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
now=$(date +%s)
DAY=86400

T=$(mktmp)
RK="$T/rk"
cp -R "$ROOT/plugins/routing-kit" "$RK"
TIDY="$RK/bin/kit-tidy"
RETAINED="$RK/bin/kit-retained"
SETTLE_LOG="$T/settle-calls"
SCRATCH_LOG="$T/scratch-calls"
export SETTLE_LOG SCRATCH_LOG
export ROUTING_KIT_HOME="$T/lib-home"
. "$RK/bin/kit-common"
. "$RK/lib/export.sh"
PY="$KIT_PYTHON3_BIN"
newhome() { H=$(mktmp); export ROUTING_KIT_HOME="$H"; KIT_HOME="$H"; R="$H/retained"; mkdir -p "$H/runs" "$R"; : > "$SETTLE_LOG"; : > "$SCRATCH_LOG"; }
iso() { test_time "$1" %Y-%m-%dT%H:%M:%SZ; }
exists() { [ -e "$R/$1" ] && echo yes || echo no; }
isrec() { [ -d "$H/runs/$1" ] && echo yes || echo no; }
has() { { [ -e "$1" ] || [ -L "$1" ]; } && echo yes || echo no; }
quiet() { find "$1" -exec touch -h -t 202001010000 {} + 2>/dev/null; }   # every entry old
status() { cut -d' ' -f1 "$H/cache/kept-copies.status" 2>/dev/null; }
tidy() { "$TIDY" --force "$@" 2>&1; }
# snap -- everything in the kit home: names, sizes, times, kinds, modes and contents
snap() { (cd "$H" && find . -print0 | sort -z | test_stat_listing 2>/dev/null; find . -type f -print0 | sort -z | xargs -0 shasum 2>/dev/null); }
# wait_sleep PID -- returns once the process PID has become `sleep`
wait_sleep() { local n=0; while [ "$(ps -o comm= -p "$1" 2>/dev/null | sed 's|.*/||')" != sleep ] && [ $n -lt 600 ]; do sleep 0.05; n=$((n + 1)); done; }

# A stand-in kit-scratch: `dir` prints $STUB_DIR (or fails like a kit-scratch without it); `clean` and `scan` record their arguments.
cat > "$RK/bin/kit-scratch" <<'STUB'
#!/bin/bash
case "${1:-}" in
  dir) [ -n "${STUB_DIR:-}" ] || { echo "usage: kit-scratch ..." >&2; exit 2; }
       [ -z "${STUB_SLOW:-}" ] || sleep "$STUB_SLOW"
       printf '%s\n' "$STUB_DIR" ;;
  clean) printf '%s\n' "$*" >> "$SCRATCH_LOG"; echo "cleaned nothing" ;;
  scan) printf '%s\n' "$*" >> "$SCRATCH_LOG"; echo "scanned, nothing deleted" ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$RK/bin/kit-scratch"
# kit-settle with a counter in front: every call is one line in $SETTLE_LOG. Without SETTLE_STUB it then is
# the real kit-settle. With it, the two listing forms list nothing and a settle answers what SETTLE_STUB names.
mv "$RK/bin/kit-settle" "$RK/bin/kit-settle.real"
cat > "$RK/bin/kit-settle" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$SETTLE_LOG"
[ -n "${SETTLE_STUB:-}" ] || exec "$(dirname "$0")/kit-settle.real" "$@"
case "${1:-}" in --recover|--quarantined) [ -z "${SETTLE_LIST:-}" ] || printf '%s\n' "$SETTLE_LIST"; exit 0 ;; esac
case "$SETTLE_STUB" in
  deleted) rm -r "$2" && echo deleted; exit 0 ;;
  liar) echo deleted; exit 0 ;;
  mismatch) rm -r "$2"; echo deleted; exit 10 ;;
  two-lines) rm -r "$2"; printf 'deleted\nand more\n'; exit 0 ;;
  unsaved) echo "unsaved: the stand-in says so"; exit 10 ;;
  busy) echo "busy: the stand-in says so"; exit 11 ;;
  error) echo "error: the stand-in says so"; exit 4 ;;
esac
STUB
chmod +x "$RK/bin/kit-settle"
# settles NAME -- how often kit-settle was asked to settle the kept copy NAME; calls -- how often any copy
settles() { grep -c -- " $R/$1 " "$SETTLE_LOG" 2>/dev/null; }
calls() { grep -vc -e '^--quarantined' -e '^--recover' "$SETTLE_LOG" 2>/dev/null; }

mk_src_repo() {
  local d; d=$(mktmp)
  git -C "$d" init -q -b main; git -C "$d" config user.email t@t; git -C "$d" config user.name T
  echo hello > "$d/a.txt"; printf '%s\n' '*.log' 'node_modules/' > "$d/.gitignore"
  git -C "$d" add a.txt .gitignore; git -C "$d" commit -q -m init
  echo "$d"
}
# real NAME HINT AGE_SECONDS -- a real, finished build in this kit home whose copy was kept: a new file, a
# changed file and an ignored log in the copy, build.patch made from it. Sets SRC, BASE, RUN (the record) and
# C (the copy's name in retained). HINT: agent-open | unsaved | oldleft (a note from before classes existed:
# no keep=, no repo=, no base=; the repo is in the run's manifest, the base in export-base).
real() {
  local hint=$2 at=$((now - $3))
  SRC=$(mk_src_repo); BASE=$(git -C "$SRC" rev-parse HEAD)
  RUN=$(run_export "$SRC" "$1") || { fail "fixture $1: export"; return 1; }
  echo new > "$RUN/wt/new.txt"; echo changed >> "$RUN/wt/a.txt"; echo notes > "$RUN/wt/debug.log"
  run_build_patch_fresh "$RUN/wt" "$SRC" "$BASE" 2>/dev/null || fail "fixture $1: build.patch"
  C=$(basename "$RUN"); mv "$RUN/wt" "$R/$C"
  case "$hint" in
    oldleft)
      printf '{"repo":"%s","cleanup":"done","ended":"%s"}\n' "$SRC" "$(iso "$at")" > "$RUN/manifest.json"
      printf 'retained_at=%s\nfrom=%s\nwhy=x; kept: files the patch does not hold (1): debug.log (ignored by git, not in build.patch)\n' "$at" "$RUN/wt" > "$R/$C.why" ;;
    *) printf 'retained_at=%s\nfrom=%s\nkeep=%s\nrepo=%s\nbase=%s\nchecked_at=%s\nwhy=x; kept: something\n' "$at" "$RUN/wt" "$hint" "$SRC" "$BASE" "$at" > "$R/$C.why" ;;
  esac
}
# fake NAME HINT AGE_SECONDS -- a kept copy that only looks like one: a folder, a note, a record whose repo
# and base are "known". Enough wherever the proof itself is not what is tested.
FAKE_REPO=$(mktmp); FAKE_BASE=0123456789abcdef0123456789abcdef01234567
fake() {
  local name=$1 hint=$2 at=$((now - $3)) d="$H/runs/$1"
  mkdir -p "$d" "$R/$name"; : > "$d/build.patch"; echo "$FAKE_BASE" > "$d/export-base"
  printf '{"repo":"%s","cleanup":"done","ended":"%s"}\n' "$FAKE_REPO" "$(iso "$at")" > "$d/manifest.json"
  echo a > "$R/$name/a.txt"; echo log > "$R/$name/log.txt"
  case "$hint" in
    oldleft) printf 'retained_at=%s\nfrom=%s\nwhy=x; kept: files the patch does not hold (1): log.txt (ignored by git, not in build.patch)\n' "$at" "$d/wt" > "$R/$name.why" ;;
    *) printf 'retained_at=%s\nfrom=%s\nkeep=%s\nrepo=%s\nbase=%s\nchecked_at=%s\nwhy=x; kept: something\n' "$at" "$d/wt" "$hint" "$FAKE_REPO" "$FAKE_BASE" "$at" > "$R/$name.why" ;;
  esac
}
# py_tidy BODY -- one tidy of this kit home (as `tidy.py run` does it) after BODY, python at the top level
# with `t` the tidy module and `home` the kit home: for acting in the moments the code names.
py_tidy() {
  "$PY" -I - "$RK/lib/tidy.py" "$H" <<PY
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location('tidy', sys.argv[1])
t = importlib.util.module_from_spec(spec); spec.loader.exec_module(t)
home = sys.argv[2]
$1
sys.exit(t.run(home, False))
PY
}

# =============================================================================================================
# Kept workspaces: nothing is deleted except by kit-settle, on its proof
# =============================================================================================================

# --- an old-style leftovers copy with its record: settled and gone, leftovers in the record, note gone -----------
newhome
real old-left oldleft $((5 * DAY)); c1=$C; run1=$RUN
out=$(tidy); code=$?
assert_eq 0 "$code" "kit-tidy exits 0"
assert_eq "no" "$(exists "$c1")" "an old-style leftovers copy whose work is in the patch is settled and gone"
assert_eq "notes" "$(cat "$run1/leftovers/debug.log" 2>/dev/null)" "its leftover file is saved in the run's record"
assert_eq "no" "$(has "$R/$c1.why")" "its note goes with it"
assert_eq "" "$(ls -A "$R")" "nothing is left in retained (no quarantine folder either)"
assert_contains "$out" "deleted workspace $c1, " "the output says what was deleted"
assert_contains "$out" "kit-tidy: deleted 1 workspaces" "and ends with a summary line"
assert_contains "$(cat "$H/tidy.log")" "deleted workspace $c1, " "the same lines are in tidy.log"
assert_eq "0 0" "$(cut -d' ' -f1,2 "$H/cache/kept-copies.status")" "the status file: nothing needs a look"
assert_eq 1 "$(settles "$c1")" "kit-settle was run on it once"
assert_contains "$(head -n 1 "$SETTLE_LOG")" "--recover" "kit-settle --recover ran before the workspaces"

# --- the same copy with a tracked file edited after it was kept: it stays, the note says unsaved, no second try ---
newhome
real edited oldleft $((5 * DAY)); c2=$C; run2=$RUN
echo "work done after the patch" >> "$R/$c2/a.txt"
find "$R/$c2" -exec touch -h -t 202001010000 {} + 2>/dev/null   # no time stamp gives it away
before=$(cd "$R/$c2" && find . -type f -not -path './.git/*' -print0 | sort -z | xargs -0 shasum)
out=$(tidy); code=$?
assert_eq 0 "$code" "an unsaved copy is not an error: exit 0"
assert_eq "yes" "$(exists "$c2")" "a copy with a tracked file edited after it was kept is not deleted (finding 1)"
assert_eq "$before" "$(cd "$R/$c2" && find . -type f -not -path './.git/*' -print0 | sort -z | xargs -0 shasum)" "and is byte for byte what it was"
note=$(cat "$R/$c2.why")
assert_contains "$note" "keep=unsaved" "its note now carries the class hint unsaved"
assert_contains "$note" "not deleted by kit-tidy: the copy no longer matches build.patch" "and the reason settle gave"
assert_contains "$note" "from=$run2/wt" "the rest of the note is kept"
assert_contains "$out" "kept workspace $c2, it needs a look: the copy no longer matches build.patch" "the output says so"
assert_eq "no" "$(has "$run2/leftovers")" "no leftovers are saved for a copy that stays"
assert_eq 1 "$(status)" "it counts for the warning"
assert_eq 1 "$(settles "$c2")" "(one settle so far)"
tidy >/dev/null
assert_eq 1 "$(settles "$c2")" "a second tidy does not stage it again: a person looks first"
assert_eq "yes" "$(exists "$c2")" "and it is still there"
assert_contains "$("$RETAINED" list)" "$c2	needs a look	" "kit-retained list shows it as needing a look"

# --- the record is gone: nothing can prove the work is saved, so it needs a look and is never tried --------------
newhome
real norec oldleft $((5 * DAY)); c3=$C; rm -r "$RUN"
real norepo oldleft $((5 * DAY)); c4=$C; printf '{"cleanup":"done"}\n' > "$RUN/manifest.json"
real nobase oldleft $((5 * DAY)); c5=$C; rm "$RUN/export-base"
real badrec oldleft $((5 * DAY)); c6=$C; mv "$RUN" "$H/moved-record"; ln -s "$H/moved-record" "$RUN"
out=$(tidy); code=$?
assert_eq "yes yes yes yes" "$(exists "$c3") $(exists "$c4") $(exists "$c5") $(exists "$c6")" "record gone, repo unknown, base unknown, record a link: never deleted"
assert_eq 0 "$(calls)" "and kit-settle is not even run on them"
assert_eq 4 "$(status)" "all four count for the warning"
assert_eq 0 "$code" "nothing failed"
list=$("$RETAINED" list)
assert_contains "$list" "$c3	needs a look	" "a copy whose record is gone is listed as needing a look"
assert_contains "$list" "its run record is missing or cannot be read" "with what stands in the way"

# --- agent-open: tried 24 hours after its check, not before ----------------------------------------------------
newhome
real ao-old agent-open $((25 * 3600)); ca=$C; runa=$RUN
real ao-young agent-open $((23 * 3600)); cb=$C
tidy >/dev/null
assert_eq "no yes" "$(exists "$ca") $(exists "$cb")" "agent-open: settled and gone after 24 hours, kept before"
assert_eq "notes" "$(cat "$runa/leftovers/debug.log" 2>/dev/null)" "agent-open: its leftovers are saved"
assert_eq "1 0" "$(settles "$ca") $(settles "$cb")" "the young one is not tried at all"
assert_contains "$("$RETAINED" list)" "$cb	rechecked at the next tidy	" "agent-open before 24 hours is listed as rechecked at the next tidy"
assert_eq 0 "$(status)" "neither needs a look"
# an agent-open copy that an agent went on working in: after 24 hours it is tried, proves unsaved, and stays
newhome
real ao-worked agent-open $((9 * DAY)); cw=$C; echo late > "$R/$cw/late.txt"
tidy >/dev/null
assert_eq "yes" "$(exists "$cw")" "agent-open with work done after the check is never deleted"
assert_contains "$("$RETAINED" list --needs-look)" "$cw	needs a look" "and is listed as needing a look"
assert_eq "keep=unsaved" "$(grep '^keep=' "$R/$cw.why")" "its one keep= line now says unsaved"

# --- busy: left as it is, and tried again at the next tidy ----------------------------------------------------
newhome
real in-use oldleft $((5 * DAY)); cu=$C
note_before=$(cat "$R/$cu.why")
( cd "$R/$cu" && exec sleep 120 ) & holder=$!
wait_sleep $holder
out=$(tidy); code=$?
assert_eq "yes" "$(exists "$cu")" "a copy a process is in stays"
assert_eq "$note_before" "$(cat "$R/$cu.why")" "busy: its note is untouched"
assert_contains "$out" "workspace $cu is in use, tried again at the next tidy" "busy: the output says so"
assert_eq 0 "$code" "busy is not an error"
assert_eq 0 "$(status)" "busy does not count for the warning"
{ kill $holder; wait $holder; } 2>/dev/null
tidy >/dev/null
assert_eq "no" "$(exists "$cu")" "busy: the next tidy tries again and, the process gone, settles it"
assert_eq 2 "$(settles "$cu")" "(two tries)"

# --- unsaved is never tried, at any age; neither is an unknown age or an unreadable note -------------------------
newhome
fake unsaved-old unsaved $((400 * DAY)); fake unsaved-young unsaved 5
fake no-age oldleft 100; sed -i.bak '/^retained_at=/d' "$R/no-age.why"; rm "$R/no-age.why.bak"
fake future agent-open 100; sed -i.bak "s/^retained_at=.*/retained_at=$((now + 5 * DAY))/; s/^checked_at=.*/checked_at=$((now + 5 * DAY))/" "$R/future.why"; rm "$R/future.why.bak"
mkdir "$R/no-note"; echo x > "$R/no-note/f"
fake odd-class nonsense $((400 * DAY))
fake long-note oldleft $((400 * DAY)); "$PY" -I -c "open('$R/long-note.why', 'a').write('x=' + 'y' * 70000 + '\n')"
out=$(SETTLE_STUB=deleted tidy)
assert_eq "yes yes yes yes yes yes yes" "$(exists unsaved-old) $(exists unsaved-young) $(exists no-age) $(exists future) $(exists no-note) $(exists odd-class) $(exists long-note)" "unsaved at 400 days, unknown ages, no note, an unknown class, a note too long to be one: all still there"
assert_eq 0 "$(calls)" "none of them was handed to kit-settle (which here would have deleted anything)"
assert_eq 7 "$(status)" "the status file counts the seven that need a look"
assert_contains "$out" "7 workspaces need a look" "the summary line says so"
list=$("$RETAINED" list)
assert_contains "$list" "no-age	age unknown	" "an unknown age is listed as age unknown"
assert_contains "$list" "unsaved-old	needs a look	" "unsaved is listed as needing a look"

# --- only the one answer `deleted` removes a note; an error ends the run with exit 4 ------------------------------
newhome; fake e1 oldleft $((5 * DAY))
out=$(SETTLE_STUB=error tidy); code=$?
assert_eq 4 "$code" "kit-settle answered error: exit 4"
assert_eq "yes yes" "$(exists e1) $(has "$R/e1.why")" "error: the copy and its note are left as they are"
assert_contains "$out" "could not settle workspace e1: the stand-in says so" "error: the output says why"
assert_eq 1 "$(status)" "error: the copy is counted as needing a look for this run (the status file)"
assert_contains "$out" "1 workspaces need a look" "error: and in the summary line"
assert_contains "$(cat "$R/e1.why")" "why=x; kept: files the patch does not hold" "error: the note is not rewritten"
for answer in liar mismatch two-lines; do
  newhome; fake odd oldleft $((5 * DAY))
  out=$(SETTLE_STUB=$answer tidy); code=$?
  assert_eq "4 yes" "$code $(has "$R/odd.why")" "an answer that is not one of settle's ($answer): exit 4, the note stays"
  case "$out" in *"deleted workspace odd"*) fail "$answer: reported as deleted" ;; *) pass ;; esac
done
newhome; fake u1 oldleft $((5 * DAY))
SETTLE_STUB=unsaved tidy >/dev/null
assert_contains "$(cat "$R/u1.why")" "keep=unsaved" "unsaved: the note is rewritten (a note with no keep= line gets one)"
assert_eq 1 "$(grep -c '^keep=' "$R/u1.why")" "with exactly one keep= line"
assert_eq "600" "$(test_mode "$R/u1.why")" "and stays private"
newhome; fake b1 agent-open $((5 * DAY))
SETTLE_STUB=busy tidy >/dev/null; SETTLE_STUB=busy tidy >/dev/null
assert_eq "2 yes" "$(settles b1) $(exists b1)" "busy: tried again at every tidy"
assert_contains "$(cat "$R/b1.why")" "keep=agent-open" "busy: the hint is unchanged"

# --- a copy outside retained's own rules is not touched: links, plain files, hidden folders ------------------------
newhome
mkdir "$H/victim"; echo precious > "$H/victim/f"; ln -s "$H/victim" "$R/linked"; printf 'retained_at=%s\nkeep=leftovers\nwhy=x\n' "$((now - 9 * DAY))" > "$R/linked.why"
mkdir -p "$R/.trash/old.1.1" "$R/.verified/half.2.2"; echo t > "$R/.trash/old.1.1/f"; echo v > "$R/.verified/half.2.2/f"
SETTLE_STUB=deleted tidy >/dev/null
assert_eq "precious" "$(cat "$H/victim/f")" "a link in retained is never followed"
assert_eq "yes" "$([ -L "$R/linked" ] && echo yes || echo no)" "and not removed"
assert_eq "t v" "$(cat "$R/.trash/old.1.1/f") $(cat "$R/.verified/half.2.2/f")" "what an earlier version left in .trash and .verified is never deleted (finding 12: no folder is adopted by its name)"
assert_eq 2 "$(status)" "and both are counted as needing a look"
assert_contains "$("$RETAINED" list --needs-look)" "$R/.verified/half.2.2	needs a look" "and listed with their place"

# =============================================================================================================
# Quarantine: a settle that was killed
# =============================================================================================================
# strand PATH -- what a settle leaves that is killed right after it took the copy at PATH aside
strand() {
  "$PY" -I - "$RK/lib" "$1" <<'PYE'
import os, sys
sys.path.insert(0, sys.argv[1])
import quarantine
parent, name = os.path.split(sys.argv[2])
quarantine.Taken(os.open(parent, os.O_RDONLY), parent, name, '', '', '')
os._exit(0)
PYE
}
newhome
fake st unsaved 100; strand "$R/st"
mkdir -p "$R/.settling/mystery/sub"; echo m > "$R/.settling/mystery/sub/f"
assert_eq "no" "$(exists st)" "(fixture) the copy is in quarantine, not under its name"
list=$("$RETAINED" list --needs-look)
assert_contains "$list" "$R/.settling/st." "a stranded copy is listed, with where it is"
assert_contains "$list" "$R/.settling/mystery	needs a look" "so is a folder in quarantine nobody has a record of"
assert_contains "$list" "; 2 need a look (" "both are counted"
"$PY" -I "$RK/lib/tidy.py" status "$H"; assert_eq 2 "$(status)" "the status file counts them until they are put back"
before=$(snap); out=$("$TIDY" --dry-run 2>&1); after=$(snap)
assert_eq "$before" "$after" "--dry-run leaves the quarantine as it is"
assert_contains "$out" "needs a look: $R/.settling/st." "--dry-run names the stranded copy"
tidy >/dev/null
assert_eq "yes" "$(exists st)" "the next tidy puts the stranded copy back under its name"
assert_eq "m" "$(cat "$R/.settling/mystery/sub/f")" "the folder without a record is left for a person"
assert_eq 2 "$(status)" "counted: the unsaved copy that is back, and the folder nobody knows"
# a record whose copy is in quarantine is not deleted as finished, in retained or in the run folder
newhome
fake qrec oldleft $((99 * DAY)); strand "$R/qrec"; rm "$R/qrec.why"   # even without its note: the quarantine names the copy
mkdir -p "$H/runs/own/.settling/x"; printf '{"ended":"%s","cleanup":"done"}\n' "$(iso $((now - 99 * DAY)))" > "$H/runs/own/manifest.json"
mkdir -p "$H/runs/empty-q/.settling"; printf '{"ended":"%s","cleanup":"done"}\n' "$(iso $((now - 99 * DAY)))" > "$H/runs/empty-q/manifest.json"; quiet "$H/runs/empty-q"
out=$("$TIDY" --dry-run 2>&1)
case "$out" in *"would delete record qrec"*|*"would delete record own"*) fail "a record with a copy in quarantine would be deleted" ;; *) pass ;; esac
assert_contains "$out" "would delete record empty-q" "an empty .settling folder holds nothing: that old record goes"

# =============================================================================================================
# Run records
# =============================================================================================================
mkrecord() { local d="$H/runs/$1"; mkdir -p "$d"; : > "$d/build.patch"; echo brief > "$d/brief.md"; }
# agefiles NAME SECONDS -- every direct entry of the record NAME looks SECONDS old: a record is as old as the
# later of its manifest's ended time and its newest file, so a fixture that says "ended 31 days ago" has to
# have files of that age too
agefiles() { find "$H/runs/$1" -maxdepth 1 -mindepth 1 -exec env TZ=UTC touch -h -t "$(test_time "$((now - $2))" %Y%m%d%H%M.%S)" {} +; }
done_at() { printf '{"ended":"%s","cleanup":"done"}\n' "$(iso $((now - $2 * DAY)))" > "$H/runs/$1/manifest.json"; agefiles "$1" $(($2 * DAY)); }
newhome
mkrecord r31; done_at r31 31
mkrecord r29; done_at r29 29
mkrecord rwt; done_at rwt 99; mkdir "$H/runs/rwt/wt"
mkrecord rpend; printf '{"ended":"%s","cleanup":"pending"}\n' "$(iso $((now - 99 * DAY)))" > "$H/runs/rpend/manifest.json"
mkrecord rkept; printf '{"ended":"%s","cleanup":"kept"}\n' "$(iso $((now - 99 * DAY)))" > "$H/runs/rkept/manifest.json"
mkrecord ralive; done_at ralive 99
sleep 60 & alive=$!; echo $alive > "$H/runs/ralive/owner.pid"
mkrecord rdead; done_at rdead 99; echo 99999 > "$H/runs/rdead/owner.pid"; agefiles rdead $((99 * DAY))
mkrecord rodd-owner; done_at rodd-owner 99; echo "not a pid" > "$H/runs/rodd-owner/owner.pid"; agefiles rodd-owner $((99 * DAY))
mkdir "$H/elsewhere"; echo precious > "$H/elsewhere/f"; printf '{"ended":"2020-01-01T00:00:00Z"}\n' > "$H/elsewhere/manifest.json"; ln -s "$H/elsewhere" "$H/runs/rlink"
mkrecord rnomanifest; quiet "$H/runs/rnomanifest"          # no manifest: the newest of its own entries (2020)
mkrecord ryoung-nomanifest
fake rkeptcopy unsaved 100; done_at rkeptcopy 99          # its workspace is in retained
mkrecord rnote-only; done_at rnote-only 99; printf 'retained_at=1\nfrom=%s\nwhy=x\n' "$H/runs/rnote-only/wt" > "$R/whatever.why"
# a manifest that cannot be read says nothing, so the record is kept at any age (finding 6)
mkrecord m-empty; : > "$H/runs/m-empty/manifest.json"
mkrecord m-invalid; echo '{"ended": "2020-01-01T00:00:00Z", "cleanup": "do' > "$H/runs/m-invalid/manifest.json"
mkrecord m-list; echo '["2020-01-01T00:00:00Z"]' > "$H/runs/m-list/manifest.json"
mkrecord m-linked; printf '{"ended":"2020-01-01T00:00:00Z","cleanup":"done"}\n' > "$H/elsewhere/m.json"; ln -s "$H/elsewhere/m.json" "$H/runs/m-linked/manifest.json"
mkrecord m-unreadable; done_at m-unreadable 99; chmod 000 "$H/runs/m-unreadable/manifest.json"
mkrecord m-folder; mkdir "$H/runs/m-folder/manifest.json"
for r in m-empty m-invalid m-list m-linked m-unreadable m-folder; do quiet "$H/runs/$r"; done
mkrecord q-content; done_at q-content 99; mkdir -p "$H/runs/q-content/.settling"; echo x > "$H/runs/q-content/.settling/note"
out=$(SETTLE_STUB=deleted tidy); code=$?; kill $alive 2>/dev/null; wait $alive 2>/dev/null
chmod 600 "$H/runs/m-unreadable/manifest.json"
assert_eq 0 "$code" "the records run exits 0"
assert_eq "no yes" "$(isrec r31) $(isrec r29)" "a record 31 days after the run ended is deleted, one at 29 days is kept"
assert_eq "yes yes yes" "$(isrec rwt) $(isrec rpend) $(isrec rkept)" "a record with wt, a pending one and one kept on purpose stay at any age"
assert_eq "yes no yes" "$(isrec ralive) $(isrec rdead) $(isrec rodd-owner)" "a live owner keeps the record, a dead one does not, an owner file that cannot be read keeps it"
assert_eq "precious" "$(cat "$H/elsewhere/f")" "a record that is a link is never followed"
assert_eq "yes" "$([ -L "$H/runs/rlink" ] && echo yes || echo no)" "and not removed"
assert_eq "no yes" "$(isrec rnomanifest) $(isrec ryoung-nomanifest)" "without a manifest the newest entry gives the end time"
assert_eq "yes yes" "$(isrec rkeptcopy) $(isrec rnote-only)" "a record whose workspace is still in retained stays; so does one that only a note still names"
assert_eq "yes yes yes yes yes yes" "$(isrec m-empty) $(isrec m-invalid) $(isrec m-list) $(isrec m-linked) $(isrec m-unreadable) $(isrec m-folder)" "an empty, invalid, non-object, linked, unreadable or folder manifest keeps the record at any age (finding 6)"
assert_eq "yes" "$(isrec q-content)" "a .settling with something in it keeps the record"
assert_contains "$out" "deleted record r31" "the output says which record went"
assert_eq "no" "$(has "$H/cache/tidy-records")" "the private folder records are taken to is gone again"
assert_eq "" "$(ls -A "$H/runs" | grep -v '^[rmq]')" "nothing of kit-tidy's own is left in runs"

# --- the record that is deleted is the one that was looked at; a fact that changes in between puts it back ---------
mkrepo() {
  local d; d=$(mktmp)
  git -C "$d" init -q -b main; git -C "$d" config user.email t@t; git -C "$d" config user.name T
  printf 'one\ntwo\nthree\n' > "$d/a.txt"; git -C "$d" add a.txt; git -C "$d" commit -q -m base
  echo "$d"
}
# kitbranch REPO NAME BASE -- refs/heads/NAME: one commit on BASE, as the kit makes it; prints the commit
kitbranch() { local tree c; tree=$(git -C "$1" rev-parse "$3^{tree}"); c=$(git -C "$1" -c user.name=k -c user.email=k@k commit-tree "$tree" -p "$3" -m "kit build $2"); git -C "$1" update-ref "refs/heads/$2" "$c"; echo "$c"; }
# oldrecord NAME REPO BASE DAYS BRANCH COMMIT -- a finished run, its copy long gone, its branch recorded
oldrecord() {
  mkrecord "$1"; printf '{"repo":"%s","base":"%s","cleanup":"done","ended":"%s","branch":"%s","branch_commit":"%s"}\n' "$2" "$3" "$(iso $((now - $4 * DAY)))" "$5" "$6" > "$H/runs/$1/manifest.json"; agefiles "$1" $(($4 * DAY))
}
heads() { git -C "$1" for-each-ref --format='%(refname:short)' refs/heads/ | tr '\n' ' '; }
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD)
c=$(kitbranch "$repo" kit-codex/racer "$base"); oldrecord racer "$repo" "$base" 31 kit-codex/racer "$c"
out=$(py_tidy "
def turn(name):
    if name == 'racer':
        path = home + '/runs/racer/manifest.json'
        fields = json.load(open(path)); fields['cleanup'] = 'pending'
        open(path, 'w').write(json.dumps(fields))
t.before_take_record = turn" 2>&1); code=$?
assert_eq "yes" "$(isrec racer)" "a record that turns pending between the look and the delete is put back (finding 6)"
assert_eq "pending" "$(jq -r .cleanup "$H/runs/racer/manifest.json")" "with its manifest as the builder wrote it"
assert_eq "brief" "$(cat "$H/runs/racer/brief.md")" "and everything in it"
assert_contains "$out" "record racer changed while it was being deleted" "the output says so"
assert_contains "$(heads "$repo")" "kit-codex/racer" "the branch goes only after the record: this one is still there"
assert_eq "no" "$(has "$H/cache/tidy-records")" "nothing is left in the private folder"
# the same with a copy that appears in it
newhome; mkrecord grows; done_at grows 31
py_tidy "
def turn(name):
    os.mkdir(home + '/runs/grows/wt')
t.before_take_record = turn" >/dev/null 2>&1
assert_eq "yes yes" "$(isrec grows) $(has "$H/runs/grows/wt")" "a record that gets a copy between the look and the delete is put back"
# another folder takes the record's name in between: neither is deleted
newhome; mkrecord swapped; done_at swapped 31
out=$(py_tidy "
def turn(name):
    os.rename(home + '/runs/swapped', home + '/the-old-one')
    os.mkdir(home + '/runs/swapped'); open(home + '/runs/swapped/fresh.txt', 'w').write('fresh')
t.before_take_record = turn" 2>&1); code=$?
assert_eq "fresh" "$(cat "$H/runs/swapped/fresh.txt" 2>/dev/null)" "a folder that took the record's name in between is not deleted"
assert_eq "brief" "$(cat "$H/the-old-one/brief.md" 2>/dev/null)" "nor is the record that was moved away"
assert_eq 4 "$code" "and the run says it could not delete what it meant to (exit 4)"
# a tidy that dies after taking a record aside: the next one puts the whole record back
aside() { # NAME [MARK] -- take the record NAME aside as a tidy does, and die; with MARK, after its deletion had begun
  "$PY" -I - "$RK/lib/tidy.py" "$H" "$1" "${2:-}" <<'PYE'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('tidy', sys.argv[1])
t = importlib.util.module_from_spec(spec); spec.loader.exec_module(t)
home, name = sys.argv[2], sys.argv[3]
runs = os.open(home + '/runs', os.O_RDONLY)
fd = t.open_aside(home, True)
entry = t.take_record(runs, fd, name, os.open(home + '/runs/' + name, os.O_RDONLY), home + '/runs')
if sys.argv[4]:
    t.write_new(fd, entry + '.deleting', b'')
    os.unlink(os.path.join(home, 'cache', t.ASIDE, entry, 'brief.md'))
os._exit(0)
PYE
}
newhome
mkrecord whole; done_at whole 5; aside whole
mkrecord begun; done_at begun 31; aside begun mark
mkdir -p "$H/cache/tidy-records/mystery"; echo x > "$H/cache/tidy-records/mystery/f"
assert_eq "no no" "$(isrec whole) $(isrec begun)" "(fixture) both records are out of runs"
before=$(snap); out=$("$TIDY" --dry-run 2>&1); after=$(snap)
assert_eq "$before" "$after" "--dry-run leaves records that were taken aside where they are"
assert_contains "$out" "would put record whole back into runs" "--dry-run says the whole one would be put back"
assert_contains "$out" "would finish deleting record begun" "and that the begun one would be finished"
out=$(tidy)
assert_eq "yes" "$(isrec whole)" "a whole record a dead tidy left aside is put back into runs"
assert_eq "brief" "$(cat "$H/runs/whole/brief.md")" "with what was in it"
assert_eq "no" "$(isrec begun)" "one whose deletion had begun is deleted the rest of the way"
assert_eq "x" "$(cat "$H/cache/tidy-records/mystery/f")" "a folder there without a note is left for a person"
assert_contains "$out" "tidy-records/mystery has no usable note" "and said"
assert_eq "mystery" "$(ls -A "$H/cache/tidy-records")" "the notes of the two that were dealt with are gone"

# =============================================================================================================
# The kit's branch: deleted only when the manifest names the ref and the commit the kit created (finding 4)
# =============================================================================================================
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD)
c=$(kitbranch "$repo" kit-codex/ours "$base"); oldrecord ours "$repo" "$base" 31 kit-codex/ours "$c"
c=$(kitbranch "$repo" kit-codex/moved "$base"); oldrecord moved "$repo" "$base" 31 kit-codex/moved "$c"
git -C "$repo" checkout -q kit-codex/moved; echo more > "$repo/more.txt"; git -C "$repo" add more.txt; git -C "$repo" commit -qm "someone's own commit"; git -C "$repo" checkout -q main
c=$(kitbranch "$repo" kit-codex/nocommit "$base"); oldrecord nocommit "$repo" "$base" 31 kit-codex/nocommit ""
c=$(kitbranch "$repo" kit-codex/legacy "$base"); mkrecord legacy
printf '{"repo":"%s","base":"%s","cleanup":"done","ended":"%s","branch":"kit-codex/legacy"}\n' "$repo" "$base" "$(iso $((now - 31 * DAY)))" > "$H/runs/legacy/manifest.json"; agefiles legacy $((31 * DAY))
c=$(kitbranch "$repo" kit-codex/linked "$base"); oldrecord linked "$repo" "$base" 31 kit-codex/linked "$c"
linked_wt=$(mktmp); git -C "$repo" worktree add -q "$linked_wt/wt" kit-codex/linked
oldrecord noref "$repo" "$base" 31 kit-codex/noref "$c"
c=$(kitbranch "$repo" kit-codex/young "$base"); oldrecord young "$repo" "$base" 5 kit-codex/young "$c"
# the case of the finding: a branch of the same name was there before, so the kit made <name>-2
theirs=$(kitbranch "$repo" kit-codex/twice "$base"); c=$(kitbranch "$repo" kit-codex/twice-2 "$base"); oldrecord twice "$repo" "$base" 31 kit-codex/twice-2 "$c"
# a manifest (an agent can write it) that names a branch outside the kit's own names, with its true tip
git -C "$repo" branch precious "$base"; oldrecord liar "$repo" "$base" 31 precious "$base"
out=$(tidy); code=$?
h=$(heads "$repo")
assert_eq 0 "$code" "the branch run exits 0"
assert_eq "no no no no no no no yes" "$(isrec ours) $(isrec moved) $(isrec nocommit) $(isrec legacy) $(isrec linked) $(isrec noref) $(isrec twice) $(isrec young)" "the 31 day old records are deleted, the 5 day old one is kept"
case "$h" in *"kit-codex/ours "*) fail "a branch whose tip is the recorded commit is deleted with its record ($h)" ;; *) pass ;; esac
case "$h" in *"kit-codex/moved "*) pass ;; *) fail "a branch whose tip moved is left ($h)" ;; esac
case "$h" in *"kit-codex/nocommit "*) pass ;; *) fail "a branch with an empty branch_commit is left ($h)" ;; esac
case "$h" in *"kit-codex/legacy "*) pass ;; *) fail "a branch of a run from before branch_commit is left ($h)" ;; esac
case "$h" in *"kit-codex/linked "*) pass ;; *) fail "a branch checked out in a linked worktree is left ($h)" ;; esac
case "$h" in *"kit-codex/young "*) pass ;; *) fail "a young record keeps its branch ($h)" ;; esac
case "$h" in *"kit-codex/twice "*) pass ;; *) fail "someone's branch of the run's name is left: no name is guessed ($h)" ;; esac
case "$h" in *"kit-codex/twice-2 "*) fail "the branch the kit recorded (-2) is deleted ($h)" ;; *) pass ;; esac
case "$h" in *"precious "*) pass ;; *) fail "a branch outside the kit's names is left, whatever the manifest says ($h)" ;; esac
assert_eq "$theirs" "$(git -C "$repo" rev-parse refs/heads/kit-codex/twice)" "and is exactly what it was"
assert_contains "$out" "dropped branch kit-codex/ours in $repo" "the output says a branch was dropped"
assert_contains "$out" "left branch kit-codex/moved in $repo: its tip is no longer the commit the kit made" "and which one was left, and why"
assert_contains "$out" "left branch kit-codex/linked in $repo: it is checked out" "also the checked-out one"
assert_eq "" "$(printf '%s\n' "$out" | grep 'branch kit-codex/noref')" "a ref the repo does not have is nothing to do and nothing to report"
assert_eq "main" "$(git -C "$repo" rev-parse --abbrev-ref HEAD)" "the repo's checkout is as it was"

# =============================================================================================================
# No bytecode next to the kit's code: its Python children never write __pycache__
# =============================================================================================================
newhome
# A python that, unlike Apple's own (which keeps bytecode in ~/Library/Caches), writes it next to the code,
# and says how it was started; the copy's kit-common is made to use it
cat > "$T/pywrap" <<'WRAP'
#!/bin/bash
printf ' %s\n' "$*" >> "$PYWRAP_LOG"
exec /usr/bin/python3 -X pycache_prefix= "$@"
WRAP
chmod +x "$T/pywrap"
RK2="$T/rk-nobytecode"; cp -R "$ROOT/plugins/routing-kit" "$RK2"
find "$RK2" \( -name __pycache__ -o -name '*.pyc' \) -prune -exec rm -r {} + 2>/dev/null   # (other tests may have left caches in the source tree)
sed -i.bak "s|^    KIT_PYTHON3_BIN=/usr/bin/python3\$|    KIT_PYTHON3_BIN=$T/pywrap|" "$RK2/bin/kit-common"; rm "$RK2/bin/kit-common.bak"
fake pyc-a unsaved 100
export PYWRAP_LOG="$T/pywrap.log"; : > "$PYWRAP_LOG"
env ROUTING_KIT_HOME="$H" "$RK2/bin/kit-tidy" --dry-run >/dev/null 2>&1
env ROUTING_KIT_HOME="$H" "$RK2/bin/kit-retained" list >/dev/null 2>&1
env ROUTING_KIT_HOME="$H" "$RK2/bin/kit-settle" --quarantined >/dev/null 2>&1
env ROUTING_KIT_HOME="$H" "$RK2/bin/kit-tidy" --force >/dev/null 2>&1
assert_eq "yes" "$([ -s "$PYWRAP_LOG" ] && echo yes || echo no)" "(fixture) the commands did start the stand-in python"
assert_eq "" "$(find "$RK2" -name __pycache__ -o -name '*.pyc')" "kit-tidy, kit-retained and kit-settle leave no __pycache__ in the plugin folder"
assert_eq "" "$(grep -v -e ' -B ' -e '^ -B ' "$PYWRAP_LOG")" "every python they start is told not to write bytecode (-B)"
assert_eq "0" "$(grep -vc -e ' -I' "$PYWRAP_LOG")" "and still runs isolated (-I)"
unset PYWRAP_LOG

# =============================================================================================================
# An orphan note: no folder of its name, nothing in quarantine for it, and more than 24 hours old, goes
# =============================================================================================================
newhome
oldnote() { TZ=UTC touch -h -t "$(test_time "$((now - $2))" %Y%m%d%H%M.%S)" "$R/$1.why"; }
fake o-old unsaved 100; rm -r "$R/o-old"; oldnote o-old $((25 * 3600))
fake o-young unsaved 100; rm -r "$R/o-young"; oldnote o-young $((23 * 3600))
fake o-kept unsaved 100; oldnote o-kept $((30 * 3600))
fake o-quar unsaved 100; strand "$R/o-quar"; oldnote o-quar $((30 * 3600))
assert_eq "no" "$(exists o-quar)" "(fixture) the copy of o-quar is in quarantine"
before=$(snap); out=$("$TIDY" --dry-run 2>&1); after=$(snap)
assert_eq "$before" "$after" "--dry-run removes no note"
assert_contains "$out" "would remove the note o-old.why" "--dry-run says which note it would remove"
out=$(tidy)
assert_eq "no yes yes yes" "$(has "$R/o-old.why") $(has "$R/o-young.why") $(has "$R/o-kept.why") $(has "$R/o-quar.why")" "an old note without a folder goes; a young one, one with its folder, one whose copy is in quarantine stay"
assert_contains "$out" "removed the note o-old.why (its copy is gone)" "one line says so"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c 'removed the note')" "and only for that one"

# =============================================================================================================
# A record's age is the later of the manifest's ended time and its newest file
# =============================================================================================================
newhome
mkrecord wrong-ended; done_at wrong-ended 99; echo late > "$H/runs/wrong-ended/late.txt"      # ended says 99 days, a file is new
mkrecord both-old; done_at both-old 99
mkrecord young-ended; done_at young-ended 5; quiet "$H/runs/young-ended"                    # files older than ended: ended counts
tidy >/dev/null
assert_eq "yes no yes" "$(isrec wrong-ended) $(isrec both-old) $(isrec young-ended)" "a record with a new file is not old, whatever its ended says; one old in both is deleted; a young ended time keeps it"

# =============================================================================================================
# A run's branch is bound to the run: exactly kit-codex/<run> or kit-gemini/<run>, then -digits at most
# =============================================================================================================
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD)
c=$(kitbranch "$repo" kit-codex/other-run "$base"); oldrecord mine "$repo" "$base" 31 kit-codex/other-run "$c"
c=$(kitbranch "$repo" kit-codex/mine2-x "$base"); oldrecord mine2 "$repo" "$base" 31 kit-codex/mine2-x "$c"
c=$(kitbranch "$repo" kit-gemini/gem "$base"); oldrecord gem "$repo" "$base" 31 kit-gemini/gem "$c"
c=$(kitbranch "$repo" kit-gemini/gem2-7 "$base"); oldrecord gem2 "$repo" "$base" 31 kit-gemini/gem2-7 "$c"
c=$(kitbranch "$repo" kit-codex/bound "$base"); oldrecord bound "$repo" "$base" 31 kit-codex/bound "$c"
c=$(kitbranch "$repo" kit-codex/gem3 "$base"); oldrecord gem3 "$repo" "$base" 31 kit-gemini/gem3 "$c"
c=$(kitbranch "$repo" kit-codex/sub/mine3 "$base"); oldrecord mine3 "$repo" "$base" 31 kit-codex/sub/mine3 "$c"
tidy >/dev/null; h=$(heads "$repo")
case "$h" in *"kit-codex/other-run "*) pass ;; *) fail "another run's branch named in a manifest is left ($h)" ;; esac
case "$h" in *"kit-codex/mine2-x "*) pass ;; *) fail "a name that is the run's plus a non-number suffix is left ($h)" ;; esac
case "$h" in *"kit-codex/sub/mine3 "*) pass ;; *) fail "a name with a folder in it is left ($h)" ;; esac
case "$h" in *"kit-gemini/gem "*) fail "kit-gemini/<run> is the run's own branch and is dropped ($h)" ;; *) pass ;; esac
case "$h" in *"kit-gemini/gem2-7 "*) fail "kit-gemini/<run>-digits is dropped ($h)" ;; *) pass ;; esac
case "$h" in *"kit-codex/bound "*) fail "kit-codex/<run> is dropped ($h)" ;; *) pass ;; esac

# =============================================================================================================
# Merged (finding 8): it frees a record's leftovers and the kit's branch, on honest evidence, and nothing else
# =============================================================================================================
# mkpatch REPO FILE FROM TO -- the patch that changes line FROM to TO, made against the repo's HEAD, into FILE
mkpatch() { sed -i.bak "s/^$3\$/$4/" "$1/a.txt"; rm "$1/a.txt.bak"; git -C "$1" diff > "$2"; git -C "$1" checkout -q -- a.txt; }
# withleft NAME -- give the record leftovers
withleft() { mkdir "$H/runs/$1/leftovers"; echo l > "$H/runs/$1/leftovers/log.txt"; echo "1 files saved" > "$H/runs/$1/leftovers.txt"; }
left() { [ -e "$H/runs/$1/leftovers" ] && [ -e "$H/runs/$1/leftovers.txt" ] && echo yes || echo no; }
digest() { (cd "$1" && find .git -type f -not -name packed-refs -not -path '.git/refs/heads/kit-codex/*' -not -path '.git/logs/*' -print0 | sort -z | xargs -0 shasum; GIT_OPTIONAL_LOCKS=0 git status --porcelain=v1; git rev-parse HEAD; shasum a.txt); }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
# mark NAME REPO DIGEST COMMIT -- the remembered answer, as a tidy writes it
mark() { printf '{"commit": "%s", "patch_sha256": "%s", "repo": "%s"}\n' "$4" "$3" "$2" > "$H/runs/$1/merged"; }

# A manifest can name a partial clone whose missing tree would start its remote command.
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD)
mkpatch "$repo" "$T/missing-tree.patch" two TWO
git -C "$repo" apply "$T/missing-tree.patch"; git -C "$repo" commit -qam merged
c=$(kitbranch "$repo" kit-codex/missing-tree "$base")
oldrecord missing-tree "$repo" "$base" 5 kit-codex/missing-tree "$c"
cp "$T/missing-tree.patch" "$H/runs/missing-tree/build.patch"; withleft missing-tree
markfile="$H/transport-ran"
printf '#!/bin/sh\ntouch "%s"\n' "$markfile" > "$H/planted"; chmod +x "$H/planted"
tree=$(git -C "$repo" rev-parse 'HEAD^{tree}')
rm "$repo/.git/objects/${tree:0:2}/${tree:2}"
cat >> "$repo/.git/config" <<CFG
[extensions]
    partialClone = origin
[remote "origin"]
    url = ext::$H/planted
    promisor = true
[protocol "ext"]
    allow = always
CFG
out=$(tidy); code=$?
assert_eq 0 "$code" "a missing partial-clone tree is uncertainty, not a housekeeping error"
assert_eq no "$(has "$markfile")" "housekeeping never runs a command from the manifest repo config"
assert_eq yes "$(isrec missing-tree)" "the uncertain run record stays"
assert_eq yes "$(left missing-tree)" "the uncertain patch keeps its leftovers"
assert_eq "$c" "$(git -C "$repo" rev-parse refs/heads/kit-codex/missing-tree)" "the uncertain patch keeps its branch"
assert_eq no "$(has "$H/runs/missing-tree/merged")" "a missing tree is never remembered as merged"

newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD)
mkpatch "$repo" "$T/p.patch" two TWO          # will be merged
mkpatch "$repo" "$T/q.patch" three THREE      # never merged
git -C "$repo" checkout -q -b side; echo s > "$repo/s.txt"; git -C "$repo" add s.txt; git -C "$repo" commit -qm side; side=$(git -C "$repo" rev-parse HEAD); git -C "$repo" checkout -q main
git -C "$repo" apply "$T/p.patch"; git -C "$repo" commit -qam "apply the patch"; head=$(git -C "$repo" rev-parse HEAD)
other=$(mkrepo)
c=$(kitbranch "$repo" kit-codex/in "$base"); oldrecord in "$repo" "$base" 5 kit-codex/in "$c"; cp "$T/p.patch" "$H/runs/in/build.patch"; withleft in
c=$(kitbranch "$repo" kit-codex/out "$base"); oldrecord out "$repo" "$base" 5 kit-codex/out "$c"; cp "$T/q.patch" "$H/runs/out/build.patch"; withleft out
oldrecord empty "$repo" "$base" 5 "" ""; withleft empty; mark empty "$repo" "$(sha "$H/runs/empty/build.patch")" "$head"
oldrecord gone-repo "$T/not-a-repo" "$base" 5 "" ""; cp "$T/p.patch" "$H/runs/gone-repo/build.patch"; withleft gone-repo
# remembered answers: believed only for this repo, this patch, and a commit still in HEAD's history
for r in believed other-repo other-digest lost-commit bare-commit; do oldrecord $r "$repo" "$base" 5 "" ""; cp "$T/q.patch" "$H/runs/$r/build.patch"; withleft $r; done
q=$(sha "$T/q.patch")
mark believed "$repo" "$q" "$base"
mark other-repo "$other" "$q" "$base"
mark other-digest "$repo" "$(sha "$T/p.patch")" "$base"
mark lost-commit "$repo" "$q" "$side"
echo "$base" > "$H/runs/bare-commit/merged"
# a workspace is never touched by it: a young agent-open copy whose patch is merged
fake ao-merged agent-open 3600; cp "$T/p.patch" "$H/runs/ao-merged/build.patch"; withleft ao-merged
printf '{"repo":"%s","base":"%s","cleanup":"done","ended":"%s"}\n' "$repo" "$base" "$(iso $((now - 3600)))" > "$H/runs/ao-merged/manifest.json"
record_before=$(cd "$H/runs/in" && ls -A | grep -v -e '^leftovers' -e '^merged$' | xargs shasum)
before=$(digest "$repo")
out=$(SETTLE_STUB=deleted tidy); code=$?
after=$(digest "$repo")
assert_eq 0 "$code" "the merged run exits 0"
assert_eq "$before" "$after" "the merged check leaves the repo's index, working tree, HEAD and objects untouched"
assert_eq "no" "$(left in)" "a record whose patch is in the repo loses its leftovers"
assert_eq "no" "$(git -C "$repo" rev-parse -q --verify refs/heads/kit-codex/in >/dev/null && echo yes || echo no)" "and the branch the kit made for it"
assert_eq "yes" "$(isrec in)" "the record itself stays (it is young)"
assert_eq "$record_before" "$(cd "$H/runs/in" && ls -A | grep -v -e '^leftovers' -e '^merged$' | xargs shasum)" "and nothing else in it is touched"
assert_eq "$repo $(sha "$T/p.patch") $head" "$(jq -r '"\(.repo) \(.patch_sha256) \(.commit)"' "$H/runs/in/merged")" "the yes is remembered with the repo, the patch's digest and the commit"
assert_eq "yes" "$(left out)" "a patch that is not in the repo: leftovers kept"
assert_eq "yes" "$(git -C "$repo" rev-parse -q --verify refs/heads/kit-codex/out >/dev/null && echo yes || echo no)" "and its branch"
assert_eq "yes yes" "$(left empty) $(left gone-repo)" "an empty patch (even with a remembered yes) and a repo that is gone: not merged"
assert_eq "no" "$(left believed)" "a remembered yes for this repo, this patch and a commit in HEAD's history is believed"
assert_eq "yes yes yes yes" "$(left other-repo) $(left other-digest) $(left lost-commit) $(left bare-commit)" "one that names another repo, another patch, a commit not in HEAD's history, or nothing but a commit is asked again"
assert_eq "yes yes" "$(exists ao-merged) $(left ao-merged)" "merged never touches a workspace, nor the record of one that is kept"
assert_eq 0 "$(calls)" "and makes nobody run kit-settle"
assert_contains "$out" "dropped leftovers of in (its patch is merged)" "the output says so"
assert_eq "" "$(ls "${TMPDIR:-/tmp}" 2>/dev/null | grep kit-merged-check)" "the temporary index (in the system temp folder) is gone"
# the whole patch is read: one over the size limit is not merged, whatever its beginning applies to
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD); mkpatch "$repo" "$T/big.patch" two TWO
git -C "$repo" apply "$T/big.patch"; git -C "$repo" commit -qam applied
oldrecord big "$repo" "$base" 5 "" ""; cp "$T/big.patch" "$H/runs/big/build.patch"; withleft big
py_tidy "t.PATCH_LIMIT = $(($(wc -c < "$T/big.patch") - 1))" >/dev/null 2>&1
assert_eq "yes" "$(left big)" "a patch over the size limit is not merged"
py_tidy "t.PATCH_LIMIT = $(($(wc -c < "$T/big.patch")))" >/dev/null 2>&1
assert_eq "no" "$(left big)" "(the same patch, within the limit, is)"
# the check reads HEAD, not the working tree; a patch whose lines were changed again after the merge is not merged
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD); mkpatch "$repo" "$T/p2.patch" two TWO
git -C "$repo" apply "$T/p2.patch"; git -C "$repo" commit -qam applied
oldrecord dirty "$repo" "$base" 5 "" ""; cp "$T/p2.patch" "$H/runs/dirty/build.patch"; withleft dirty
echo "dirty work" >> "$repo/a.txt"; echo untracked > "$repo/u.txt"; git -C "$repo" add u.txt
before=$(digest "$repo"); tidy >/dev/null; after=$(digest "$repo")
assert_eq "$before" "$after" "a dirty working tree and a staged file are untouched by the merged check"
assert_eq "no" "$(left dirty)" "and the merged patch is found (the check reads HEAD, not the working tree)"
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD); mkpatch "$repo" "$T/p3.patch" two TWO
git -C "$repo" apply "$T/p3.patch"; git -C "$repo" commit -qam applied
sed -i.bak 's/^TWO$/something else/' "$repo/a.txt"; rm "$repo/a.txt.bak"; git -C "$repo" commit -qam again
oldrecord later "$repo" "$base" 5 "" ""; cp "$T/p3.patch" "$H/runs/later/build.patch"; withleft later
tidy >/dev/null
assert_eq "yes" "$(left later)" "a patch whose lines were changed again after it was merged is not merged"

# =============================================================================================================
# The warning (finding 13): every workspace that needs a look is counted, wherever it is, by the disk it uses
# =============================================================================================================
newhome
# what kit-gemini-build leaves when staging is refused: the copy in the run folder, the run marked kept
mkdir -p "$H/runs/gem/wt"; echo work > "$H/runs/gem/wt/f"
printf '{"cleanup":"kept","cleanup_reason":"refusing to stage the build: too big","ended":"%s"}\n' "$(iso $((now - 3600)))" > "$H/runs/gem/manifest.json"
mkdir -p "$H/runs/stuck/wt"; printf '{"cleanup":"pending","ended":"%s"}\n' "$(iso $((now - 2 * DAY)))" > "$H/runs/stuck/manifest.json"; echo 99999 > "$H/runs/stuck/owner.pid"
mkdir -p "$H/runs/waiting/wt"; printf '{"cleanup":"pending","ended":"%s"}\n' "$(iso $((now - 3600)))" > "$H/runs/waiting/manifest.json"
mkdir -p "$H/runs/owned/wt"; printf '{"cleanup":"pending","ended":"%s"}\n' "$(iso $((now - 2 * DAY)))" > "$H/runs/owned/manifest.json"; echo $$ > "$H/runs/owned/owner.pid"
agefiles stuck $((2 * DAY)); agefiles owned $((2 * DAY))
mkdir -p "$H/runs/working/wt"
out=$(tidy)
assert_eq 2 "$(status)" "a copy a run kept in its run folder, and one a pending run without an owner left, are counted; a run still at work is not"
assert_contains "$out" "2 workspaces need a look" "the summary line says so"
list=$("$RETAINED" list --needs-look)
assert_contains "$list" "$H/runs/gem/wt	needs a look	its run kept it on purpose: refusing to stage the build: too big" "list --needs-look shows the kept Gemini copy with where it is and why"
assert_contains "$list" "$H/runs/stuck/wt	needs a look	" "and the copy of the run that cannot finish"
assert_eq "" "$(printf '%s\n' "$list" | grep -e runs/waiting -e runs/owned -e runs/working)" "and not the copies of runs that are still at work"
assert_eq "work" "$(cat "$H/runs/gem/wt/f")" "nothing touches those copies"
# disk actually used: allocated blocks, a file with several names once
newhome
fake big1 unsaved 100; fake big2 unsaved 100
dd if=/dev/urandom of="$R/big1/data" bs=1048576 count=2 2>/dev/null
ln "$R/big1/data" "$R/big1/data-again"; ln "$R/big1/data" "$R/big2/data-too"
"$PY" -I -c "f = open('$R/big2/sparse', 'wb'); f.truncate(10**9)"
"$PY" -I "$RK/lib/tidy.py" status "$H"
kb=$(cut -d' ' -f2 "$H/cache/kept-copies.status")
if [ "$kb" -ge 2048 ] && [ "$kb" -lt 2300 ]; then pass; else fail "a 2 MB file with three names in two copies, and an empty 1 GB sparse file, count as about 2 MB of disk (got $kb KB)"; fi
list=$("$RETAINED" list --needs-look)
assert_eq "$(cut -d' ' -f1,2 "$H/cache/kept-copies.status")" "$(printf '%s\n' "$list" | sed -n 's/.*; \([0-9]*\) need a look (\([0-9]*\) KB,.*/\1 \2/p')" "the status file and the summary line of list --needs-look carry the same count and size"
# the same agreement with something in every place
newhome
fake a-look unsaved 100; fake b-fine agent-open 60
mkdir -p "$H/runs/gem2/wt"; echo work > "$H/runs/gem2/wt/f"; printf '{"cleanup":"kept"}\n' > "$H/runs/gem2/manifest.json"
fake c-stranded unsaved 100; strand "$R/c-stranded"
mkdir -p "$R/.trash/old.1.1"
"$PY" -I "$RK/lib/tidy.py" status "$H"
list=$("$RETAINED" list --needs-look)
assert_eq "4" "$(status)" "retained, run folder, quarantine and an old .trash entry: four need a look"
assert_eq "$(cut -d' ' -f1,2 "$H/cache/kept-copies.status")" "$(printf '%s\n' "$list" | sed -n 's/.*; \([0-9]*\) need a look (\([0-9]*\) KB,.*/\1 \2/p')" "list --needs-look agrees with the status file"
assert_eq 4 "$(printf '%s\n' "$list" | grep -c '	needs a look	')" "and shows the same four"
assert_eq "" "$(printf '%s\n' "$list" | grep b-fine)" "and not the copy that only waits"
assert_contains "$("$RETAINED" list)" "b-fine	rechecked at the next tidy" "(which the plain list shows)"

# =============================================================================================================
# Fix round 3: the states and places of the new kit-settle, a symbolic ref, a manifest that says nothing known,
# a copy in a run folder with an unreadable manifest
# =============================================================================================================
# partial (a deletion that was cut short) needs a look; a state tidy does not know is an unreadable listing
newhome
fake p-kept unsaved 100
mkdir -p "$H/cache" "$H/retained/.settling/p-part.1"; echo half > "$H/retained/.settling/p-part.1/f"
part_line=$(printf 'partial\t%s\t%s\t-\t%s\tdeleting it was cut short' "$R/.settling/p-part.1" "$R/p-part" "$now")
out=$(SETTLE_STUB=unsaved SETTLE_LIST="$part_line" "$PY" -I "$RK/lib/tidy.py" status "$H" 2>&1); code=$?
assert_eq "2" "$(status)" "a partial copy in quarantine is counted as needing a look (status file)"
list=$(SETTLE_STUB=unsaved SETTLE_LIST="$part_line" "$RETAINED" list --needs-look 2>&1)
assert_contains "$list" "$R/.settling/p-part.1	needs a look" "kit-retained list --needs-look shows it"
assert_contains "$(SETTLE_STUB=unsaved SETTLE_LIST="$part_line" tidy)" "2 workspaces need a look" "and the summary of a tidy counts it"
assert_eq "half" "$(cat "$R/.settling/p-part.1/f")" "and nothing touches what is left"
mkrecord proved-rec; done_at proved-rec 99
proved_line=$(printf 'proved\t%s\t%s\t-\t%s\tx' "$R/.settling/z.1" "$R/z" "$now")
out=$(SETTLE_STUB=unsaved SETTLE_LIST="$proved_line" tidy)
assert_contains "$out" "the quarantine next to the kept copies could not be read; no record is deleted in this run" "the old state proved is not known any more: the listing is unreadable"
assert_eq "yes" "$(isrec proved-rec)" "and no record is deleted then"

# finding 2: a ref that turned into a symbolic ref to another branch deletes nothing but is left, and named
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD)
kitbranch "$repo" kit-codex/sym "$base" >/dev/null; oldrecord sym "$repo" "$base" 31 kit-codex/sym "$base"
git -C "$repo" symbolic-ref refs/heads/kit-codex/sym refs/heads/main
out=$(tidy); code=$?
assert_eq 0 "$code" "a symbolic ref in place of the kit's branch: the tidy exits 0"
assert_eq "yes" "$(git -C "$repo" rev-parse -q --verify refs/heads/main >/dev/null && echo yes || echo no)" "main survives (the tip was read through the link and the delete followed it)"
assert_eq "refs/heads/main" "$(git -C "$repo" symbolic-ref -q refs/heads/kit-codex/sym)" "the symbolic ref is left as it was"
assert_contains "$out" "left branch kit-codex/sym in $repo: it is a symbolic ref" "and the log names it"
assert_eq "no" "$(isrec sym)" "(the old record itself is deleted as usual)"
# the same for a merged record, which drops the branch sooner
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD); mkpatch "$repo" "$T/s.patch" two TWO; git -C "$repo" apply "$T/s.patch"; git -C "$repo" commit -qam applied
kitbranch "$repo" kit-codex/sym2 "$base" >/dev/null; oldrecord sym2 "$repo" "$base" 5 kit-codex/sym2 "$base"; cp "$T/s.patch" "$H/runs/sym2/build.patch"; withleft sym2
git -C "$repo" symbolic-ref refs/heads/kit-codex/sym2 refs/heads/main
tidy >/dev/null
assert_eq "yes refs/heads/main" "$(git -C "$repo" rev-parse -q --verify refs/heads/main >/dev/null && echo yes || echo no) $(git -C "$repo" symbolic-ref -q refs/heads/kit-codex/sym2)" "merged: main survives and the symbolic ref is left"
# the delete itself does not follow a ref (git update-ref --no-deref): a ref that becomes symbolic after the look
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD)
kitbranch "$repo" kit-codex/late "$base" >/dev/null
res=$("$PY" -I - "$RK/lib/tidy.py" "$repo" "$base" <<'PYE'
import importlib.util, subprocess, sys
spec = importlib.util.spec_from_file_location('tidy', sys.argv[1])
t = importlib.util.module_from_spec(spec); spec.loader.exec_module(t)
repo, base = sys.argv[2], sys.argv[3]
real = t.branch_state
def late(repo_, ref, commit):
    answer = real(repo_, ref, commit)
    subprocess.run(['git', '-C', repo_, 'symbolic-ref', ref, 'refs/heads/main'], check=True)
    return answer
t.branch_state = late
print(t.drop_branch(repo, 'refs/heads/kit-codex/late', base)[0])
PYE
)
assert_eq "yes" "$(git -C "$repo" rev-parse -q --verify refs/heads/main >/dev/null && echo yes || echo no)" "a ref that turns symbolic between the look and the delete does not take main with it"

# finding 11: a manifest that is there must say a known value for the run to be finished
newhome
for v in 'null' '5' '"weird"' '["done"]' '""'; do
  n="cl$(printf '%s' "$v" | tr -dc 'a-z0-9')"; mkrecord "$n"
  printf '{"ended":"%s","cleanup":%s}\n' "$(iso $((now - 99 * DAY)))" "$v" > "$H/runs/$n/manifest.json"; agefiles "$n" $((99 * DAY))
done
mkrecord nokey; printf '{"ended":"%s"}\n' "$(iso $((now - 99 * DAY)))" > "$H/runs/nokey/manifest.json"; agefiles nokey $((99 * DAY))
mkrecord gone99; printf '{"ended":"%s","cleanup":"gone"}\n' "$(iso $((now - 99 * DAY)))" > "$H/runs/gone99/manifest.json"; agefiles gone99 $((99 * DAY))
mkrecord done99; done_at done99 99
mkrecord nomani; quiet "$H/runs/nomani"
tidy >/dev/null
assert_eq "yes yes yes yes yes yes" "$(isrec clnull) $(isrec cl5) $(isrec clweird) $(isrec cldone) $(isrec cl) $(isrec nokey)" "a manifest whose cleanup is null, a number, an unknown word, a list, empty, or missing is not a finished run: kept at any age"
assert_eq "no no no" "$(isrec gone99) $(isrec done99) $(isrec nomani)" "done and gone (what the builders write), and a run with no manifest at all, are aged by their files as before"

# a copy in a run folder whose manifest cannot be read and whose owner is not alive: counted once its files are 24 hours old
newhome
for n in unr-old unr-young unr-alive unr-nomani; do mkdir -p "$H/runs/$n/wt"; echo w > "$H/runs/$n/wt/f"; done
for n in unr-old unr-young unr-alive; do echo '{not json' > "$H/runs/$n/manifest.json"; done
echo 99999 > "$H/runs/unr-old/owner.pid"; echo 99999 > "$H/runs/unr-young/owner.pid"; echo $$ > "$H/runs/unr-alive/owner.pid"
agefiles unr-old $((2 * DAY)); agefiles unr-alive $((2 * DAY)); agefiles unr-nomani $((2 * DAY))
tidy >/dev/null
assert_eq 1 "$(status)" "only the copy with an unreadable manifest, no live owner and files over 24 hours old is counted"
list=$("$RETAINED" list --needs-look)
assert_contains "$list" "$H/runs/unr-old/wt	needs a look	" "and it is listed, with where it is"
assert_eq "" "$(printf '%s\n' "$list" | grep -e unr-young -e unr-alive -e unr-nomani)" "not a young one, one with a live owner, or one with no manifest at all (a direct build)"
assert_eq "w" "$(cat "$H/runs/unr-old/wt/f")" "and nothing touches it"

# leftovers in every place: files and listing go when the patch is merged, the commits bundle never
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD); mkpatch "$repo" "$T/l.patch" two TWO; git -C "$repo" apply "$T/l.patch"; git -C "$repo" commit -qam applied
places() { (cd "$H/runs/$1" && ls -A | grep '^leftovers' | tr '\n' ' '); }
for n in multi onlytwo onlybundle; do oldrecord $n "$repo" "$base" 5 "" ""; cp "$T/l.patch" "$H/runs/$n/build.patch"; done
for k in "" -2 -3; do mkdir "$H/runs/multi/leftovers$k"; echo l > "$H/runs/multi/leftovers$k/f"; echo "1 files saved" > "$H/runs/multi/leftovers$k.txt"; echo bundle > "$H/runs/multi/leftovers$k-commits.bundle"; done
mkdir "$H/runs/onlytwo/leftovers-2"; echo l > "$H/runs/onlytwo/leftovers-2/f"; echo "1 files saved" > "$H/runs/onlytwo/leftovers-2.txt"
echo bundle > "$H/runs/onlybundle/leftovers-commits.bundle"
out=$(tidy)
assert_eq "leftovers-2-commits.bundle leftovers-3-commits.bundle leftovers-commits.bundle " "$(places multi)" "a merged record loses the files and the listing of every place, and keeps every commits bundle"
assert_eq "" "$(places onlytwo)" "a record with only a later place (leftovers-2) loses it too"
assert_eq "leftovers-commits.bundle " "$(places onlybundle)" "a record with only a commits bundle keeps it"
assert_contains "$out" "dropped leftovers of multi (its patch is merged)" "the log says what went"
assert_eq "" "$(printf '%s\n' "$out" | grep onlybundle)" "and a bundle alone is not 'leftovers' to drop: nothing is said or done"
assert_eq "bundle" "$(cat "$H/runs/multi/leftovers-2-commits.bundle")" "(the bundle is untouched)"
mkdir "$H/runs/multi/leftovers-4"; : > "$H/runs/multi/leftovers-4.txt"; agefiles multi $((31 * DAY)); printf '{"ended":"%s","cleanup":"done"}\n' "$(iso $((now - 31 * DAY)))" > "$H/runs/multi/manifest.json"; agefiles multi $((31 * DAY))
tidy >/dev/null
assert_eq "no" "$(isrec multi)" "a bundle goes with its record at 30 days"
# dry run says the same and writes nothing
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD); mkpatch "$repo" "$T/l2.patch" two TWO; git -C "$repo" apply "$T/l2.patch"; git -C "$repo" commit -qam applied
oldrecord dry2 "$repo" "$base" 5 "" ""; cp "$T/l2.patch" "$H/runs/dry2/build.patch"; mkdir "$H/runs/dry2/leftovers-2"; echo "1 files saved" > "$H/runs/dry2/leftovers-2.txt"
mark dry2 "$repo" "$(sha "$T/l2.patch")" "$(git -C "$repo" rev-parse HEAD)"
out=$("$TIDY" --dry-run 2>&1)
assert_contains "$out" "would drop leftovers of dry2 (its patch is merged)" "--dry-run: a later place counts"
assert_eq "leftovers-2 leftovers-2.txt " "$(places dry2)" "and nothing is dropped"

# =============================================================================================================
# --dry-run (finding 11)
# =============================================================================================================
newhome
fake x oldleft $((5 * DAY))
SETTLE_STUB=deleted "$TIDY" --dry-run --background >/dev/null 2>&1; code=$?
assert_eq 2 "$code" "--dry-run with --background is a usage error"
SETTLE_STUB=deleted "$TIDY" --background --force --dry-run >/dev/null 2>&1
assert_eq 2 "$?" "in any order, and with --force too"
sleep 2
assert_eq "yes" "$(exists x)" "and nothing ran: the copy a real run would have settled is there"
assert_eq "" "$(cat "$SETTLE_LOG")" "kit-settle was not called in any form"
assert_eq "no" "$(has "$H/cache")" "nothing was written"

# everything a real run would act on, in one home; the dry run writes nothing anywhere and runs nothing that writes
newhome; repo=$(mkrepo); base=$(git -C "$repo" rev-parse HEAD)
mkpatch "$repo" "$T/d.patch" two TWO; git -C "$repo" apply "$T/d.patch"; git -C "$repo" commit -qam applied; head=$(git -C "$repo" rev-parse HEAD)
real d-left oldleft $((9 * DAY)); cd1=$C; real d-ao agent-open $((30 * 3600)); cd2=$C; real d-young agent-open 60; cd3=$C
fake d-look unsaved 100
mkrecord oldrec; done_at oldrec 40
c=$(kitbranch "$repo" kit-codex/oldbr "$base"); oldrecord oldbr "$repo" "$base" 40 kit-codex/oldbr "$c"
c=$(kitbranch "$repo" kit-codex/known "$base"); oldrecord known "$repo" "$base" 5 kit-codex/known "$c"; cp "$T/d.patch" "$H/runs/known/build.patch"; withleft known; mark known "$repo" "$(sha "$T/d.patch")" "$head"
oldrecord ask "$repo" "$base" 5 "" ""; cp "$T/d.patch" "$H/runs/ask/build.patch"; withleft ask
mkdir -p "$H/runs/gem/wt"; echo w > "$H/runs/gem/wt/f"; printf '{"cleanup":"kept"}\n' > "$H/runs/gem/manifest.json"
fake d-stranded unsaved 100; strand "$R/d-stranded"
mkdir -p "$H/cache" "$T/scratch-d"; : > "$H/cache/tidy.stamp"
rsnap() { (cd "$1" && find . -print0 | sort -z | test_stat_listing; find . -type f -print0 | sort -z | xargs -0 shasum); }
: > "$SETTLE_LOG"
before=$(snap); rbefore=$(rsnap "$repo"); sbefore=$(rsnap "$SRC")
out=$(STUB_DIR="$T/scratch-d" "$TIDY" --dry-run 2>&1); code=$?
after=$(snap); rafter=$(rsnap "$repo"); safter=$(rsnap "$SRC")
assert_eq 0 "$code" "--dry-run: exit 0"
assert_eq "$before" "$after" "--dry-run leaves the kit home byte-identical (every name, size, time, mode and content; folders included)"
assert_eq "$rbefore" "$rafter" "--dry-run leaves the repo of the records byte-identical (.git included)"
assert_eq "$sbefore" "$safter" "--dry-run leaves the source repo of a copy byte-identical"
assert_eq "" "$(grep -v '^--quarantined' "$SETTLE_LOG")" "--dry-run runs kit-settle only as --quarantined: no settle, no --check, no --recover"
assert_eq "scan --root $T/scratch-d" "$(cat "$SCRATCH_LOG")" "--dry-run runs kit-scratch scan, never clean"
assert_contains "$out" "would settle $cd1, " "--dry-run: would settle an old leftovers copy"
assert_contains "$out" "(deleted only if its work proves to be in the patch)" "--dry-run: and says what that means"
assert_contains "$out" "would settle $cd2, " "--dry-run: an agent-open copy that is old enough"
case "$out" in *"would settle $cd3"*) fail "--dry-run: a young agent-open copy would be settled" ;; *) pass ;; esac
assert_contains "$out" "would delete record oldrec" "--dry-run: would delete an old record"
assert_contains "$out" "would drop branch kit-codex/oldbr in $repo" "--dry-run: and drop the branch the kit made for one"
assert_contains "$out" "would drop leftovers of known (its patch is merged)" "--dry-run: a remembered merged answer is used"
assert_contains "$out" "would drop branch kit-codex/known in $repo" "--dry-run: with its branch"
assert_contains "$out" "would ask git whether the patch of ask is merged" "--dry-run: a merged check that needs an index of its own is only announced"
assert_contains "$out" "needs a look: $R/d-look, " "--dry-run: the needs-a-look list, a kept copy"
assert_contains "$out" "needs a look: $H/runs/gem/wt, " "--dry-run: a copy in its run folder"
assert_contains "$out" "needs a look: $R/.settling/d-stranded." "--dry-run: a copy in quarantine"
assert_contains "$out" "kit-tidy: would settle 2 workspaces (" "--dry-run: the summary line"
assert_contains "$out" "would delete 2 records; 3 workspaces need a look (" "--dry-run: with the records and what needs a look"
assert_contains "$out" "scratch: scanned, nothing deleted" "--dry-run: and what kit-scratch scan said"
assert_eq "no" "$(has "$H/cache/kept-copies.status")" "--dry-run: no status file"
assert_eq "no" "$(has "$H/tidy.log")" "--dry-run: no log"
assert_eq "no" "$(has "$H/cache/tidy.lock")" "--dry-run: no lock file"
assert_eq "" "$(ls "${TMPDIR:-/tmp}" 2>/dev/null | grep kit-merged-check)" "--dry-run: no temporary index anywhere"
# the lock held by another run does not stop a dry run
( KIT_TIDY_LOCKED=1 "$PY" "$RK/lib/with_lock.py" "$H/cache/tidy.lock" -- sleep 5 ) & lockpid=$!
sleep 0.5
out=$("$TIDY" --dry-run 2>&1); assert_contains "$out" "would settle $cd1" "--dry-run runs although the lock is held"
kill $lockpid 2>/dev/null; wait $lockpid 2>/dev/null
"$TIDY" --dry-run --force >/dev/null 2>&1; assert_eq 0 "$?" "--dry-run with --force is still a dry run"
assert_eq "yes" "$(exists "$cd1")" "which settles nothing"

# =============================================================================================================
# kit-tidy's own mechanics (a stand-in kit-settle answers `deleted`)
# =============================================================================================================
export SETTLE_STUB=deleted
# --- the lock: a second kit-tidy while one runs exits quietly --------------------------------------------------
newhome; fake lk oldleft 100
( STUB_DIR="$T/x" STUB_SLOW=3 "$TIDY" --force >/dev/null 2>&1 ) & first=$!
sleep 1
out=$("$TIDY" --force 2>&1); code=$?
assert_eq 0 "$code" "a second --force while one runs: exit 0"
assert_eq "" "$out" "and it says nothing"
wait $first
assert_eq no "$(exists lk)" "the first run did the work"
assert_eq 1 "$(grep -c 'kit-tidy: deleted' "$H/tidy.log")" "and only one run is in the log"
# nothing age-based: an old lock file with nobody holding it is simply taken
newhome; fake lk2 oldleft 100; mkdir -p "$H/cache"; : > "$H/cache/tidy.lock"; touch -t 202001010000 "$H/cache/tidy.lock"
"$TIDY" --force >/dev/null 2>&1
assert_eq no "$(exists lk2)" "a lock file nobody holds is no lock, however old or new"
# a lock file that is a link is refused: a quiet exit 0, nothing run
newhome; fake lk3 oldleft 100; mkdir -p "$H/cache"; ln -s "$H/victim" "$H/cache/tidy.lock"
"$TIDY" --force >/dev/null 2>&1; assert_eq 0 "$?" "a link as the lock file: exit 0"
assert_eq yes "$(exists lk3)" "and nothing is run"
assert_eq "no" "$([ -e "$H/victim" ] && echo yes || echo no)" "and nothing is written through it"

# --- the hourly stamp, --force, ROUTING_KIT_TIDY=off, --background, the log, kit-scratch (as before) ----------------
newhome; fake s1 oldleft 100; mkdir -p "$T/scratch-a"
out=$(STUB_DIR="$T/scratch-a" "$TIDY" 2>&1); assert_eq 0 "$?" "a plain run exits 0"
assert_eq no "$(exists s1)" "a plain run tidies"
assert_contains "$(cat "$SCRATCH_LOG")" "clean --root $T/scratch-a --apply" "kit-tidy cleans the folder kit-scratch dir names"
assert_contains "$out" "scratch: cleaned nothing" "and says what it printed"
assert_eq yes "$([ -e "$H/cache/tidy.stamp" ] && echo yes || echo no)" "the hourly stamp is written"
fake s2 oldleft 100; "$TIDY" >/dev/null 2>&1
assert_eq yes "$(exists s2)" "a second run within the hour does nothing"
"$TIDY" --force >/dev/null 2>&1; assert_eq no "$(exists s2)" "--force skips the hourly limit"
touch -t 202001010000 "$H/cache/tidy.stamp"; fake s3 oldleft 100; "$TIDY" >/dev/null 2>&1
assert_eq no "$(exists s3)" "a stamp older than an hour lets the next run go"
newhome; fake ns oldleft 100
out=$(env -u STUB_DIR "$TIDY" 2>&1); assert_eq 0 "$?" "no kit-scratch dir: exit 0"
assert_eq "" "$(cat "$SCRATCH_LOG" 2>/dev/null)" "no kit-scratch dir: clean was not called"
assert_eq no "$(exists ns)" "no kit-scratch dir: the tidy still ran"
newhome; mkdir "$H/x"; out=$(STUB_DIR="$T/does-not-exist" "$TIDY" 2>&1); assert_eq "" "$(cat "$SCRATCH_LOG" 2>/dev/null)" "a folder that does not exist is not cleaned"
newhome; fake ns2 oldleft 100; mv "$RK/bin/kit-scratch" "$RK/bin/kit-scratch.keep"
"$TIDY" >/dev/null 2>&1; assert_eq 0 "$?" "no kit-scratch at all: exit 0"; assert_eq no "$(exists ns2)" "no kit-scratch at all: the tidy still ran"
mv "$RK/bin/kit-scratch.keep" "$RK/bin/kit-scratch"
newhome; fake lg oldleft 100; i=0; while [ $i -lt 700 ]; do echo "old line $i"; i=$((i + 1)); done > "$H/tidy.log"
"$TIDY" >/dev/null 2>&1; n=$(wc -l < "$H/tidy.log" | tr -d ' ')
[ "$n" -le 500 ] && pass || fail "the log is cut to 500 lines (got $n)"
assert_contains "$(tail -n 1 "$H/tidy.log")" "kit-tidy: deleted" "the newest line is the last"
assert_eq "" "$(grep -c '^old line 0$' "$H/tidy.log" | grep -v '^0$')" "the oldest lines go first"
newhome; fake off1 oldleft 100
ROUTING_KIT_TIDY=off "$TIDY" --background >/dev/null 2>&1; assert_eq 0 "$?" "off: --background exits 0"
sleep 1.5; assert_eq yes "$(exists off1)" "off: --background does nothing"
ROUTING_KIT_TIDY=off "$TIDY" >/dev/null 2>&1; assert_eq no "$(exists off1)" "off only stops --background"
# done LOGFILE -- wait until the detached run has written its summary line (so it is over before the next section)
finished() { local n=0; while [ $n -lt 150 ] && ! grep -q 'kit-tidy: deleted' "$1" 2>/dev/null; do sleep 0.2; n=$((n + 1)); done; }
newhome; fake bg1 oldleft 100
start=$(date +%s); out=$(ROUTING_KIT_TIDY= STUB_DIR="$T/scratch-a" STUB_SLOW=3 "$TIDY" --background 2>&1); code=$?; took=$(( $(date +%s) - start ))
assert_eq 0 "$code" "--background exits 0"; assert_eq "" "$out" "--background prints nothing"
[ "$took" -le 1 ] && pass || fail "--background returns at once (took ${took}s)"
n=0; while [ $n -lt 100 ] && [ "$(exists bg1)" = yes ]; do sleep 0.2; n=$((n + 1)); done
assert_eq no "$(exists bg1)" "--background: the work is done after the caller has gone"
finished "$H/tidy.log"
ROUTING_KIT_TIDY= ROUTING_KIT_HOME="$T/no/such/home" "$TIDY" --background >/dev/null 2>&1; assert_eq 0 "$?" "--background with a kit home that does not exist: still exit 0"
finished "$T/no/such/home/tidy.log"
"$TIDY" --bogus >/dev/null 2>&1; assert_eq 2 "$?" "an unknown option: exit 2"

# --- every build triggers it -----------------------------------------------------------------------------------------
newhome; fake trig1 oldleft 100
( export ROUTING_KIT_TIDY=; KIT_HOME="$H"; . "$RK/lib/export.sh"; run_sweep_stale; echo "returned $?" > "$H/sweep-rc" )
assert_eq "returned 0" "$(cat "$H/sweep-rc")" "run_sweep_stale still returns 0"
n=0; while [ $n -lt 100 ] && [ "$(exists trig1)" = yes ]; do sleep 0.2; n=$((n + 1)); done
assert_eq no "$(exists trig1)" "run_sweep_stale starts a background tidy"
finished "$H/tidy.log"
newhome; fake trig2 oldleft 100
( export ROUTING_KIT_TIDY=off; KIT_HOME="$H"; . "$RK/lib/export.sh"; run_sweep_stale )
sleep 1.5; assert_eq yes "$(exists trig2)" "with ROUTING_KIT_TIDY=off run_sweep_stale starts nothing"
newhome
( export ROUTING_KIT_TIDY=; KIT_HOME="$H"; . "$RK/lib/export.sh"; mv "$RK/bin/kit-tidy" "$RK/bin/kit-tidy.keep"; run_sweep_stale; echo "returned $?" > "$H/sweep-rc"; mv "$RK/bin/kit-tidy.keep" "$RK/bin/kit-tidy" )
assert_eq "returned 0" "$(cat "$H/sweep-rc")" "a missing kit-tidy never fails run_sweep_stale"
unset SETTLE_STUB

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
