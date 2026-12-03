#!/bin/bash
# Independent part 4 of codex_build_paseo; every original case runs once.
. "$(dirname "$0")/cases/codex_build_paseo_setup.sh"

# 8.1b3 item 4: the sweep archives stopped agents that finished earlier kit runs left open, and
# only those: named by a manifest of this transport, run done or gone, still listed by Paseo and
# not running, shown by Paseo with exactly the recorded id and that run's cwd.
invoke "$T/repo" retire-home
mkdir -p "$STUB_WTS/agents"
mkrun() { # NAME CLEANUP [REPO]
 mkdir -p "$home/runs/m1-$1"
 jq -n --arg a "$1" --arg c "$2" --arg repo "${3:-$T/repo}" --arg base "$base" --arg wt "$home/runs/m1-$1/wt" \
  '{agent:$a,repo:$repo,base:$base,worktree:$wt,started:"2020-01-01T00:00:00Z",cleanup:$c,archived:false}' > "$home/runs/m1-$1/manifest.json"
}
mkagent() { # ID CWD STATUS PERMISSIONS-JSON [REPORTED-ID]
 jq -n --arg id "${5:-$1}" --arg cwd "$2" --arg st "$3" --argjson perms "$4" \
  '{Id:$id,Cwd:$cwd,Status:$st,Archived:false,PendingPermissions:$perms}' > "$STUB_WTS/agents/$1.json"
}
mkrun leak-done done;       mkagent leak-done "$home/runs/m1-leak-done/wt" idle '[]'
mkrun leak-gone gone;       mkagent leak-gone "$home/runs/m1-leak-gone/wt" idle '[]'
mkrun leak-perm done;       mkagent leak-perm "$home/runs/m1-leak-perm/wt" idle '[{"id":"p1"}]'
mkrun leak-run done;        mkagent leak-run "$home/runs/m1-leak-run/wt" running '[]'
mkrun leak-unlisted done;   mkagent leak-unlisted "$home/runs/m1-leak-unlisted/wt" idle '[]'
mkrun leak-cwd done;        mkagent leak-cwd "$T/repo" idle '[]'
mkrun leak-id done;         mkagent leak-id "$home/runs/m1-leak-id/wt" idle '[]' some-other-agent
mkrun leak-kept kept;       mkagent leak-kept "$home/runs/m1-leak-kept/wt" idle '[]'
mkrun leak-temp done /tmp/kit-test-no-such-repo; mkagent leak-temp "$home/runs/m1-leak-temp/wt" idle '[]'
mkdir -p "$home/runs/m1-leak-legacy"
echo '{"agent":"leak-legacy","cleanup":"done","exit":"0"}' > "$home/runs/m1-leak-legacy/manifest.json"
mkagent leak-legacy "$home/runs/m1-leak-legacy/wt" idle '[]'
mkagent someone-else "$T/repo" idle '[]'
export STUB_LS='[{"id":"leak-done","status":"idle"},{"id":"leak-gone","status":"idle"},{"id":"leak-perm","status":"idle"},{"id":"leak-run","status":"running"},{"id":"leak-cwd","status":"idle"},{"id":"leak-id","status":"idle"},{"id":"leak-kept","status":"idle"},{"id":"leak-temp","status":"idle"},{"id":"leak-legacy","status":"idle"},{"id":"someone-else","status":"idle"}]'
sweep_home
label='sweep archives the stopped agents of done and gone earlier runs'
if grep -qx 'archive leak-done' "$STUB_ARGS" && grep -qx 'archive leak-gone' "$STUB_ARGS" &&
 jq -e '.archived == true' "$home/runs/m1-leak-done/manifest.json" >/dev/null && jq -e '.archived == true and .cleanup == "gone"' "$home/runs/m1-leak-gone/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='sweep leaves waiting, running, unlisted, wrong-cwd, wrong-id, kept, temp-dir and legacy agents alone'
if ! grep -qxE '(archive|stop) (leak-perm|leak-run|leak-unlisted|leak-cwd|leak-id|leak-kept|leak-temp|leak-legacy)' "$STUB_ARGS" &&
 jq -e '.archived == false' "$home/runs/m1-leak-perm/manifest.json" >/dev/null && jq -e '.archived == false' "$home/runs/m1-leak-cwd/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='sweep never looks at an agent no manifest names'
if ! grep -q 'someone-else' "$STUB_ARGS" && ! grep -qE '^(inspect|archive) (leak-unlisted|leak-run|leak-legacy|leak-kept)' "$STUB_ARGS"; then pass; else fail "$label"; fi
label='sweep makes exactly the two archive calls and no workspace or stop call'
if [ "$(grep -c '^archive ' "$STUB_ARGS")" -eq 2 ] && ! grep -Eq '^(stop|workspace archive) ' "$STUB_ARGS"; then pass; else fail "$label"; fi
sweep_home
unset STUB_LS
label='a second sweep has nothing left to archive'
check test "$(grep -c '^archive ' "$STUB_ARGS")" -eq 0
rm -rf "$STUB_WTS/agents"
# Review B2: `paseo archive` also archives an agent's open children, and `paseo workspace archive`
# every agent in the workspace. Neither is called while agents the kit did not start would go too.
invoke "$T/repo" retire-children
mkdir -p "$STUB_WTS/agents"
mkrun leak-parent done;     mkagent leak-parent "$home/runs/m1-leak-parent/wt" idle '[]'
mkrun leak-single done;     mkagent leak-single "$home/runs/m1-leak-single/wt" idle '[]'
echo '[{"id":"unrecorded-child","status":"running"}]' > "$STUB_WTS/children-leak-parent.json"
export STUB_LS='[{"id":"leak-parent","status":"idle"},{"id":"leak-single","status":"idle"},{"id":"unrecorded-child","status":"running"}]'
sweep_home
label='sweep leaves a finished agent with an open child agent alone'
if ! grep -qx 'archive leak-parent' "$STUB_ARGS" && jq -e '.archived == false' "$home/runs/m1-leak-parent/manifest.json" >/dev/null &&
 grep -qx 'archive leak-single' "$STUB_ARGS"; then pass; else fail "$label"; fi
rm -f "$STUB_WTS/children-leak-parent.json"
sweep_home
unset STUB_LS
label='sweep archives that agent once it has no open child'
check grep -qx 'archive leak-parent' "$STUB_ARGS"
rm -rf "$STUB_WTS/agents"
echo '[{"id":"unrecorded-child","status":"running"}]' > "$STUB_WTS/children-agent-from-paseo-762.json"
invoke "$T/repo" finish-children
label='finish with an open child agent archives neither the agent nor the workspace'
if [ "$code" -eq 0 ] && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS" && [ -s "$run/build.patch" ] &&
 jq -e '.archived == false and .workspace_archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null &&
 printf '%s\n' "$out" | grep -q 'open child agents'; then pass; else fail "$label"; fi
label='its copy is retained all the same'
check test "$(cat "$home/retained/$(basename "$run")/NEW.txt" 2>/dev/null)" = work
rm -f "$STUB_WTS/children-agent-from-paseo-762.json"
sweep_home
label='the next sweep archives both once the child is gone'
if grep -qx 'workspace archive workspace-762' "$STUB_ARGS" && jq -e '.archived == true and .workspace_archived == true and .cleanup == "done"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export STUB_OTHER_IN_TREE=yes
invoke "$T/repo" finish-occupant
unset STUB_OTHER_IN_TREE
label='another open agent in the same folder: workspace not archived'
if [ "$code" -eq 0 ] && ! grep -q '^workspace archive' "$STUB_ARGS" && jq -e '.workspace_archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# No path deletes a copy an agent worked in before its files are safe. Files git ignores are in no patch
# and no branch, so a pending run swept as done used to lose them; now they are saved in the record's
# leftovers folder first (the checked patch holds the rest), and then the copy is deleted.
export STUB_STATUS=permission
invoke "$T/repo" ignored-files
unset STUB_STATUS
printf 'artifact.json\n' > "$run/wt/.gitignore"; echo '{"unique":"work-4711"}' > "$run/wt/artifact.json"
sweep_home
kept="$home/retained/$(basename "$run")"
label='sweep of a pending run saves files git ignores in the record, then deletes the copy'
if jq -e '.cleanup == "done"' "$run/manifest.json" >/dev/null && [ ! -e "$run/wt" ] && ! grep -q 'work-4711' "$run/build.patch" &&
 grep -q 'work-4711' "$run/leftovers/artifact.json" 2>/dev/null && [ ! -e "$kept" ] && grep -q 'NEW.txt' "$run/build.patch"; then pass; else fail "$label"; fi
# The stale cleanup has no manifest to go by here. It still never deletes a copy an agent may have
# worked in; only a copy that still carries the agent-not-started mark is deleted.
stale_home=$(cachetmp)
for kind in unreadable-manifest no-manifest never-started; do
 mkdir -p "$stale_home/runs/$kind/wt"; echo precious > "$stale_home/runs/$kind/wt/work.txt"
done
echo 'not json' > "$stale_home/runs/unreadable-manifest/manifest.json"
: > "$stale_home/runs/never-started/agent-not-started"
touch -t 202001010000 "$stale_home/runs/unreadable-manifest" "$stale_home/runs/no-manifest" "$stale_home/runs/never-started"
ROUTING_KIT_HOME="$stale_home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_sweep_stale' _ "$BIN"
label='stale cleanup retains a copy whose manifest is unreadable'
if [ ! -e "$stale_home/runs/unreadable-manifest/wt" ] && [ "$(cat "$stale_home/retained/unreadable-manifest/work.txt" 2>/dev/null)" = precious ]; then pass; else fail "$label"; fi
label='stale cleanup retains a copy without a manifest'
if [ ! -e "$stale_home/runs/no-manifest/wt" ] && [ "$(cat "$stale_home/retained/no-manifest/work.txt" 2>/dev/null)" = precious ]; then pass; else fail "$label"; fi
# Review finding 1: a file in the run dir is no permission to delete; an agent can write it.
label='stale cleanup retains a copy even when a file says no agent was started'
if [ ! -e "$stale_home/runs/never-started/wt" ] && [ "$(cat "$stale_home/retained/never-started/work.txt" 2>/dev/null)" = precious ]; then pass; else fail "$label"; fi
# A second copy with the same run name never replaces the first.
mkdir -p "$stale_home/runs/no-manifest/wt"; echo second > "$stale_home/runs/no-manifest/wt/work.txt"
ROUTING_KIT_HOME="$stale_home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_cleanup "$2" again' _ "$BIN" "$stale_home/runs/no-manifest"
label='a retained copy is never overwritten by a later one of the same name'
if [ "$(cat "$stale_home/retained/no-manifest/work.txt")" = precious ] && [ "$(cat "$stale_home/retained/no-manifest-2/work.txt" 2>/dev/null)" = second ] && grep -q '^why=again$' "$stale_home/retained/no-manifest-2.why"; then pass; else fail "$label"; fi
# Review finding 1 (Paseo): the agent recreates the "not started" mark and removes the started
# one. Its ignored file is saved in the record's leftovers all the same, before the copy goes.
export STUB_SHAPE=fakemark
invoke "$T/repo" forged-marks
unset STUB_SHAPE
label='forged run-dir marks do not get the copy deleted before its ignored file is saved'
if [ "$code" -eq 0 ] && [ ! -e "$run/wt" ] && ! grep -q 'work-0815' "$run/build.patch" &&
 grep -q 'work-0815' "$run/leftovers/artifact.json" 2>/dev/null; then pass; else fail "$label"; fi
# Review finding 3: the workspace is archived by id, so any agent that may be in it blocks the
# archive, whatever its cwd. An agent is "maybe in it" unless Paseo shows it is older than the run.
mkdir -p "$STUB_WTS/agents"
mkother() { # ID CWD CREATED
 jq -n --arg id "$1" --arg cwd "$2" --arg at "$3" '{Id:$id,Cwd:$cwd,Status:"running",Archived:false,CreatedAt:$at,PendingPermissions:[]}' > "$STUB_WTS/agents/$1.json"
}
mkother detached-worker "$T/repo" 2099-01-01T00:00:00.000Z
export STUB_LS="$(jq -cn --arg cwd "$T/repo" '[{id:"agent-from-paseo-762",status:"idle"},{id:"detached-worker",status:"running",cwd:$cwd}]')"
invoke "$T/repo" member-elsewhere
label='an agent created since the run started blocks the workspace archive, whatever its cwd'
if [ "$code" -eq 0 ] && ! grep -q '^workspace archive' "$STUB_ARGS" && [ -s "$run/build.patch" ] &&
 jq -e '.workspace_archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null &&
 printf '%s\n' "$out" | grep -q 'another open agent may be in this workspace'; then pass; else fail "$label"; fi
mkother detached-worker "$T/repo" 2020-01-01T00:00:00.000Z
sweep_home
label='an agent older than the run cannot be in its workspace: the sweep archives it'
if grep -qx 'workspace archive workspace-762' "$STUB_ARGS" && jq -e '.workspace_archived == true and .cleanup == "done"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
rm -f "$STUB_WTS/agents/detached-worker.json"
export STUB_LS='[{"id":"agent-from-paseo-762","status":"idle"},{"id":"unreadable-agent","status":"running"}]' STUB_INSPECT_OTHER_FAIL=yes
invoke "$T/repo" member-unreadable
unset STUB_LS STUB_INSPECT_OTHER_FAIL
label='an agent Paseo cannot describe blocks the workspace archive'
if [ "$code" -eq 0 ] && ! grep -q '^workspace archive' "$STUB_ARGS" && jq -e '.workspace_archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
rm -rf "$STUB_WTS/agents"
# The Paseo agent runs as a worker (the owner's helper passed KIT_ROLE=worker; worker sessions get worker rules).
label='paseo run passes --env KIT_ROLE=worker'
check grep -q '^run .*--env KIT_ROLE=worker' "$STUB_ARGS"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
