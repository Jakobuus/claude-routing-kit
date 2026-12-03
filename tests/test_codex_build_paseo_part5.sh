#!/bin/bash
# Independent part 5 of codex_build_paseo; every original case runs once.
. "$(dirname "$0")/cases/codex_build_paseo_setup.sh"

# ---- A pending run that cannot make a patch is retained after 24 h; the run record is safe ----
hours_ago() { date -u -v-"$1"H +%FT%TZ 2>/dev/null || date -u -d "$1 hours ago" +%FT%TZ; }
age_run() { # HOURS-SINCE-ENDED HOURS-SINCE-STARTED
 jq --arg e "$(hours_ago "$1")" --arg s "$(hours_ago "$2")" '.ended=$e | .started=$s' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
}
nopatch_run() { # NAME: a finished build whose tree cannot be staged (nested repo): pending, tree kept
 export STUB_NESTED_GIT=yes
 invoke "$T/repo" "$1"
 unset STUB_NESTED_GIT
}
nopatch_run staging-reason
label='staging.stderr keeps what staging printed'
check test -s "$run/staging.stderr"
why=$(head -n 1 "$run/staging.stderr")
label='the first line of staging.stderr is in result.md and in the build output'
if [ -n "$why" ] && grep -qF -- "$why" "$run/result.md" && printf '%s\n' "$out" | grep -qF -- "$why"; then pass; else fail "$label"; fi
label='result.md keeps the agent message too'
check grep -qx 'stub final message' "$run/result.md"
sweep_home
label='sweeps do not repeat the staging line in result.md'
check test "$(grep -cF -- "$why" "$run/result.md")" = 1
# Old enough: the tree moves to retained with the reason, the agent and workspace are archived, done.
nopatch_run old-nopatch
age_run 25 26
sweep_home
kept="$home/retained/$(basename "$run")"
label='24 h without a patch: the tree is in retained, not in the run folder'
if [ ! -e "$run/wt" ] && [ -f "$kept/NEW.txt" ]; then pass; else fail "$label"; fi
label='the retained note says why, with the staging message'
if grep -q 'kept: no build.patch saved' "$home/retained/$(basename "$run").why" && grep -q 'no verified patch after 24 h' "$home/retained/$(basename "$run").why" && grep -qF -- "$(head -n 1 "$run/staging.stderr")" "$home/retained/$(basename "$run").why"; then pass; else fail "$label"; fi
label='manifest says done with kept_why; agent and workspace archived'
if jq -e '.cleanup == "done" and .archived == true and .workspace_archived == true and (.kept_why | contains("kept: no build.patch saved")) and .patch == ""' "$run/manifest.json" >/dev/null &&
 grep -qx 'archive agent-from-paseo-762' "$STUB_ARGS" && grep -qx 'workspace archive workspace-762' "$STUB_ARGS"; then pass; else fail "$label"; fi
cp "$run/manifest.json" "$run/m.before"
sweep_home
label='a second sweep does nothing more'
if ! grep -Eq '^(stop|archive|workspace archive) ' "$STUB_ARGS" && cmp -s "$run/m.before" "$run/manifest.json"; then pass; else fail "$label"; fi
# Younger than 24 h (ended an hour ago, even though it started long ago): as before.
nopatch_run young-nopatch
age_run 1 2000
sweep_home
label='a run that ended 1 h ago stays pending with its tree'
if [ -f "$run/wt/NEW.txt" ] && jq -e '.cleanup == "pending" and (has("kept_why") | not)' "$run/manifest.json" >/dev/null && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS" && [ ! -e "$home/retained/$(basename "$run")" ]; then pass; else fail "$label"; fi
# A run with no ended time counts from started.
nopatch_run no-ended
jq --arg s "$(hours_ago 30)" '.ended = "" | .started = $s' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
sweep_home
label='no ended time: started counts'
if [ ! -e "$run/wt" ] && jq -e '.cleanup == "done"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# An old run whose agent is still running, or waits on a permission: the existing rules, no retain.
nopatch_run old-running
age_run 25 26
export STUB_RUNNING=yes
sweep_home
unset STUB_RUNNING
label='old run with a running agent: stop is tried and unconfirmed; tree kept, still pending'
if [ -f "$run/wt/NEW.txt" ] && grep -q '^stop ' "$STUB_ARGS" && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS" && jq -e '.cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
nopatch_run old-permission
age_run 25 26
mkdir -p "$STUB_WTS/agents"
mkagent agent-from-paseo-762 "$run/wt" idle '[{"id":"p1"}]'
sweep_home
label='old run waiting on a permission: tree kept, still pending'
if [ -f "$run/wt/NEW.txt" ] && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS" && jq -e '.cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
rm -rf "$STUB_WTS/agents"
nopatch_run young-running
age_run 1 2
export STUB_RUNNING=yes
sweep_home
unset STUB_RUNNING
label='young run with a running agent: not even stopped'
if ! grep -q '^stop ' "$STUB_ARGS" && [ -f "$run/wt/NEW.txt" ]; then pass; else fail "$label"; fi
# Another open agent that may be in the workspace: the tree still moves, the workspace stays open.
nopatch_run old-shared
age_run 25 26
export STUB_LS='[{"id":"agent-from-paseo-762","status":"idle"},{"id":"neighbour","status":"running","cwd":"/elsewhere"}]'
mkdir -p "$STUB_WTS/agents"
jq -n '{Id:"neighbour",Cwd:"/elsewhere",Status:"running",Archived:false,CreatedAt:"2099-01-01T00:00:00.000Z",PendingPermissions:[]}' > "$STUB_WTS/agents/neighbour.json"
sweep_home
unset STUB_LS
rm -rf "$STUB_WTS/agents"
label='another open agent: tree retained, workspace left open, run done'
if [ ! -e "$run/wt" ] && ! grep -q '^workspace archive' "$STUB_ARGS" && jq -e '.cleanup == "done" and .workspace_archived == false' "$run/manifest.json" >/dev/null &&
 printf '%s\n' "$sweep_out" | grep -q 'workspace not archived'; then pass; else fail "$label"; fi
# A tree that cannot be moved stays, and the run stays pending.
nopatch_run old-stuck
age_run 25 26
ROUTING_KIT_KEEP_RUNS=1 sweep_home
label='a tree that cannot be moved stays and the run stays pending'
if [ -f "$run/wt/NEW.txt" ] && jq -e '.cleanup == "pending" and (has("kept_why") | not)' "$run/manifest.json" >/dev/null && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS"; then pass; else fail "$label"; fi
# Two sweeps at the same moment: one does the work, the record stays valid JSON.
nopatch_run twin-sweeps
age_run 25 26
: > "$STUB_ARGS"
sweep_cmd='. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; codex_paseo_sweep'
(STUB_INSPECT_DELAY=0.2 ROUTING_KIT_HOME="$home" bash -c "$sweep_cmd" _ "$BIN" > "$T/twin1.out" 2>&1 &)
(STUB_INSPECT_DELAY=0.2 ROUTING_KIT_HOME="$home" bash -c "$sweep_cmd" _ "$BIN" > "$T/twin2.out" 2>&1 &)
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40; do
 jq -e '.cleanup == "done"' "$run/manifest.json" >/dev/null 2>&1 && break
 sleep 0.5
done
sleep 1
label='two sweeps at once: the manifest is valid JSON and done'
check jq -e '.cleanup == "done" and .archived == true' "$run/manifest.json"
label='two sweeps at once: only one archived the agent'
check test "$(grep -cx 'archive agent-from-paseo-762' "$STUB_ARGS")" = 1
label='two sweeps at once: the other said it skipped'
if grep -q 'another sweep is running' "$T/twin1.out" "$T/twin2.out"; then pass; else fail "$label"; fi
rm -f "$T/twin1.out" "$T/twin2.out"
WITH_LOCK="$(dirname "$BIN")/../lib/with_lock.py"
# The lock is a file the kernel holds. A leftover file, of any age, is no obstacle...
nopatch_run lock-leftover
age_run 25 26
echo leftover > "$home/cache/paseo-sweep.lock"
touch -t 202001010000 "$home/cache/paseo-sweep.lock"
sweep_home
label='a leftover lock file nobody holds is taken: the run is finished'
check jq -e '.cleanup == "done"' "$run/manifest.json"
# ...and a held one makes the sweep skip, however old the file looks (no age rule: a long sweep keeps it).
nopatch_run lock-held
age_run 25 26
python3 -I "$WITH_LOCK" "$home/cache/paseo-sweep.lock" -- sleep 60 >/dev/null 2>&1 &
holder=$!
sleep 1
touch -t 202001010000 "$home/cache/paseo-sweep.lock"
sweep_home
label='a held lock makes the sweep skip, though its file is old; nothing was touched'
if [ -f "$run/wt/NEW.txt" ] && jq -e '.cleanup == "pending"' "$run/manifest.json" >/dev/null && ! grep -q '^inspect ' "$STUB_ARGS" &&
 printf '%s\n' "$sweep_out" | grep -q 'another sweep is running'; then pass; else fail "$label"; fi
label='the lock folder of the old design is gone: no mkdir lock is left in cache'
check test -f "$home/cache/paseo-sweep.lock"
# The lock lasts until the last holder exits, the command included: stop both, and wait until it is let go.
child=$(pgrep -P "$holder" | head -1)
kill -KILL "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
[ -z "$child" ] || kill -KILL "$child" 2>/dev/null
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  python3 -I "$WITH_LOCK" "$home/cache/paseo-sweep.lock" -- true >/dev/null 2>&1 && break
  sleep 0.25
done
sweep_home
label='after the holder was killed with SIGKILL the next sweep takes the lock'
check jq -e '.cleanup == "done"' "$run/manifest.json"
label='the lock file is not a run folder for the stale cleanup'
touch -t 202001010000 "$home/cache" "$home/cache/paseo-sweep.lock"
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_sweep_stale' _ "$BIN"
check test -f "$home/cache/paseo-sweep.lock"
# An empty or invalid manifest is left exactly as it is, and a foreign temp file is not used.
mkdir -p "$home/runs/m2-empty/wt" "$home/runs/m2-garbage/wt"
: > "$home/runs/m2-empty/manifest.json"
echo '{"agent": ' > "$home/runs/m2-garbage/manifest.json"
echo half-written > "$home/runs/m2-empty/manifest.json.tmp"
sweep_home
label='an empty manifest is not changed by the sweep'
check test ! -s "$home/runs/m2-empty/manifest.json"
label='an invalid manifest is not changed by the sweep'
check test "$(cat "$home/runs/m2-garbage/manifest.json")" = '{"agent": '
label='a temp file of someone else named manifest.json.tmp is never used'
check test "$(cat "$home/runs/m2-empty/manifest.json.tmp")" = half-written
# A failed rewrite keeps the old manifest and leaves no temp file behind.
echo '{"cleanup":"pending"}' > "$home/runs/m2-garbage/manifest.json"
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; codex_paseo_update "$2" "this is not jq"' _ "$BIN" "$home/runs/m2-garbage/manifest.json" 2>/dev/null
label='a failed manifest rewrite keeps the old manifest and leaves no temp file'
if [ "$(cat "$home/runs/m2-garbage/manifest.json")" = '{"cleanup":"pending"}' ] && [ "$(ls "$home/runs/m2-garbage" | grep -c manifest)" = 1 ]; then pass; else fail "$label"; fi
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; codex_paseo_update "$2" ".cleanup = \"x\""' _ "$BIN" "$home/runs/m2-garbage/manifest.json"
label='a good manifest rewrite replaces the manifest'
check jq -e '.cleanup == "x"' "$home/runs/m2-garbage/manifest.json"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
