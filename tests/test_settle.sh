#!/bin/bash
# Independent part 1 of settle; every original case runs once.
. "$(dirname "$0")/cases/settle_setup.sh"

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

# R1: budget 95 seconds for a real settle with one clone delayed by 61 seconds.
# Only the timing adapter is stood in; git, staging and lsof are real.
build slow-clone
shim=$(mktmp)
printf '#!/bin/bash\nsleep 61\nexec /usr/bin/git "$@"\n' > "$shim/git"
chmod +x "$shim/git"
started=$(date +%s)
out=$(kit_python3 - "$ROOT/plugins/routing-kit/lib" "$H" "$RUN" "$WT" "$SRC" "$BASE" "$shim/git" <<'PYSLOW'
import subprocess, sys
sys.path.insert(0, sys.argv[1])
import settle
real = subprocess.Popen
def delayed(argv, **kwargs):
    if argv[0] == 'git' and 'clone' in argv:
        argv = [sys.argv[7]] + argv[1:]
    return real(argv, **kwargs)
subprocess.Popen = delayed
sys.exit(settle.main(['settle'] + sys.argv[2:7]))
PYSLOW
); rc=$?
assert_eq "0 deleted" "$rc $out" "a clone longer than 60 seconds still settles"
elapsed=$(($(date +%s) - started))
assert_eq yes "$([ "$elapsed" -ge 60 ] && [ "$elapsed" -lt 95 ] && echo yes || echo no)" "slow clone completes within its 95 second test budget ($elapsed s)"

build failed-clone
settle "$RUN" "$WT" "$SRC/missing" "$BASE"
assert_eq 4 "$rc" "a failed real clone is an error"
assert_contains "$out" "clone failed" "a failed clone names the failed operation"
assert_eq yes "$(test -d "$WT" && echo yes || echo no)" "a failed clone keeps the copy"

# P5: a clone of the source omits commits no ref reaches; fetch that exact base.
orphan_source() {
  local old
  old=$(git -C "$SRC" symbolic-ref --short HEAD)
  git -C "$SRC" checkout -q --orphan replacement
  git -C "$SRC" rm -q -rf .
  echo unrelated > "$SRC/unrelated"
  git -C "$SRC" add unrelated; commit_in "$SRC" replacement
  git -C "$SRC" branch -D "$old" >/dev/null
}
build unreachable-base; orphan_source
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "a base on no source branch: deleted"
build unreachable-bundle
# Empty working-tree patch, but an agent's empty commit still requires bundle verification.
git -C "$WT" checkout -q -- a.txt; rm "$WT/new.txt" "$WT/debug.log"
git -C "$WT" -c user.name=a -c user.email=a@b commit -q --allow-empty -m empty
patch_it; orphan_source
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq "0 deleted" "$rc $out" "an empty patch with commits and an unreachable source base: deleted"
assert_eq yes "$([ -f "$RUN/leftovers-commits.bundle" ] && echo yes || echo no)" "the empty commit was saved"
for patch_kind in work empty; do
  build "missing-base-$patch_kind"
  if [ "$patch_kind" = empty ]; then
    git -C "$WT" checkout -q -- a.txt; rm "$WT/new.txt" "$WT/debug.log"; patch_it
  fi
  SRC=$(mk_src_repo)
  # Make a different root object, even when both fixtures were created in the same second.
  echo different >> "$SRC/a.txt"; git -C "$SRC" add a.txt
  git -C "$SRC" -c user.name=a -c user.email=a@b commit -q --amend -m unrelated
  git -C "$SRC" reflog expire --expire=now --all; git -C "$SRC" prune --expire=now
  settle "$RUN" "$WT" "$SRC" "$BASE"
  assert_eq 4 "$rc" "missing base ($patch_kind patch): fetch failed"
  assert_contains "$out" "fetch failed" "missing base ($patch_kind patch): fetch error names the operation"
  assert_eq yes "$(test -d "$WT" && echo yes || echo no)" "failed fetch keeps the copy"
done

build reused-base
work=$(mktmp)
kit_python3 - "$ROOT/plugins/routing-kit/lib" "$SRC" "$BASE" "$work" <<'PYINIT'
import sys
sys.path.insert(0, sys.argv[1])
import settle
settle.base_clone(*sys.argv[2:])
PYINIT
# The source gains a commit after this clone was made, then gives up its branch.
echo later > "$SRC/later"; git -C "$SRC" add later; commit_in "$SRC" later
next_base=$(git -C "$SRC" rev-parse HEAD)
old=$(git -C "$SRC" symbolic-ref --short HEAD)
git -C "$SRC" checkout -q --orphan replacement; git -C "$SRC" rm -q -rf .
echo unrelated > "$SRC/unrelated"; git -C "$SRC" add unrelated; commit_in "$SRC" replacement
git -C "$SRC" branch -D "$old" >/dev/null
got=$(kit_python3 - "$ROOT/plugins/routing-kit/lib" "$SRC" "$next_base" "$work" <<'PYREUSE'
import sys
sys.path.insert(0, sys.argv[1])
import settle
try:
    clone = settle.base_clone(*sys.argv[2:])
    print(settle.git_ok(['-C', clone, 'cat-file', '-e', sys.argv[3] + '^{commit}']))
except TypeError:
    print('base_clone does not accept a base')
PYREUSE
)
assert_eq True "$got" "a reused verification clone fetches its missing base by id"

# R1 review experiments: real git and lsof, including unusual path bytes.
build review-names
names=$(printf 'cafe\314\201[*]?\nline')
mkdir "$H/$names"
mv "$SRC" "$H/$names/repo$names"; SRC="$H/$names/repo$names"
mv "$RUN" "$H/$names/record$names"; RUN="$H/$names/record$names"
WT="$RUN/wt"; mv "$WT" "$RUN/copy$names"; WT="$RUN/copy$names"
# Give the kit home, repo and copy each NFD, wildcard and newline bytes.
ROUTING_KIT_HOME="$H/$names"; export ROUTING_KIT_HOME; KIT_HOME="$ROUTING_KIT_HOME"
printf 'named work\n' > "$WT/$names.txt"
printf 'named leftover\n' > "$WT/$names.log"
patch_it
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq '0 deleted' "$rc $out" 'NFD, glob and newline paths: deleted'
assert_contains "$(cat "$RUN/build.patch")" '+named work' 'unusual paths: patch holds the work'
assert_eq 'named leftover' "$(cat "$RUN/leftovers/$names.log")" 'unusual paths: leftover saved under its exact name'

build review-linked-base
linked="$H/linked"
git -C "$SRC" worktree add -q -b amended "$linked"
printf 'original base\n' > "$linked/base.txt"; git -C "$linked" add base.txt; commit_in "$linked" original
# Export the original linked-worktree HEAD, then amend that branch away from it.
SRC="$linked"; BASE=$(git -C "$SRC" rev-parse HEAD)
RUN=$(run_export "$SRC" review-linked-amend); WT="$RUN/wt"
printf 'amended base\n' > "$SRC/base.txt"; git -C "$SRC" add base.txt
git -C "$SRC" -c user.name=a -c user.email=a@b commit -q --amend -m amended
git -C "$SRC" reflog expire --expire=now --all
assert_eq '' "$(git -C "$SRC" branch --contains "$BASE")" 'amended linked worktree: base on no branch'
printf 'agent work\n' > "$WT/agent.txt"; git -C "$WT" add agent.txt; commit_in "$WT" agent
agent=$(git -C "$WT" rev-parse HEAD); patch_it
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq '0 deleted' "$rc $out" 'amended linked worktree, expired reflog and agent commit: deleted'
assert_eq yes "$([ -s "$RUN/leftovers-commits.bundle" ] && echo yes || echo no)" 'agent history saved in bundle'
git -C "$SRC" bundle verify "$RUN/leftovers-commits.bundle" >/dev/null 2>&1
assert_eq 0 "$?" 'saved bundle verifies against linked source'
restore=$(mktmp); git clone -q "$SRC" "$restore/repo" 2>/dev/null
git -C "$restore/repo" fetch -q "$RUN/leftovers-commits.bundle" 'refs/*:refs/review/*' 2>/dev/null
assert_eq 'agent work' "$(git -C "$restore/repo" show "$agent:agent.txt")" 'bundle restores exact agent commit'

build review-sigkill
ready="$H/proof-ready"
"$KIT_PYTHON3_BIN" -I -B - "$ROOT/plugins/routing-kit/lib" "$H" "$RUN" "$WT" "$SRC" "$BASE" "$ready" <<'PYKILL' > "$H/killed.out" 2>&1 &
import pathlib, sys, time
sys.path.insert(0, sys.argv[1])
import settle
real = settle.base_clone
def pause(*args):
    clone = real(*args)
    # During the proof, after real git finished; the quarantine lock is still held.
    pathlib.Path(sys.argv[7]).touch()
    time.sleep(90)
    return clone
settle.base_clone = pause
sys.exit(settle.main(['settle'] + sys.argv[2:7]))
PYKILL
victim=$!; n=0
while [ ! -e "$ready" ] && kill -0 "$victim" 2>/dev/null && [ "$n" -lt 400 ]; do sleep 0.05; n=$((n + 1)); done
assert_eq yes "$([ -e "$ready" ] && echo yes || echo no)" 'SIGKILL fixture reached the proof'
kill -9 "$victim"; wait "$victim" 2>/dev/null
listing=$("$SETTLE" --quarantined "$RUN")
assert_contains "$listing" 'stranded' 'SIGKILL during proof leaves stranded copy'
settle "$RUN" "$WT" "$SRC" "$BASE"
assert_eq '0 deleted' "$rc $out" 'next settle recovers SIGKILL copy and deletes'
assert_eq yes "$(quarantine_empty "$WT")" 'SIGKILL recovery leaves no quarantine'

build review-three
pids=''
for n in 1 2 3; do
  ("$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" > "$H/concurrent-$n.out" 2>&1; echo "$?" > "$H/concurrent-$n.rc") &
  pids="$pids $!"
done
for pid in $pids; do wait "$pid"; done
deleted=0; refused=0
for n in 1 2 3; do
  case "$(cat "$H/concurrent-$n.rc") $(cat "$H/concurrent-$n.out")" in
    '0 deleted') deleted=$((deleted + 1));;
    '4 error: '*|'11 busy: '*) refused=$((refused + 1));;
    *) fail "concurrent settle $n: $(cat "$H/concurrent-$n.out")";;
  esac
done
assert_eq '1 2' "$deleted $refused" 'three concurrent settles: one deletes, two refuse'
assert_eq yes "$(gone "$WT")" 'concurrent settles remove the saved copy'
assert_eq '' "$("$SETTLE" --quarantined "$RUN")" 'concurrent settles leave nothing stranded'


echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
