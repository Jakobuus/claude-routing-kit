#!/bin/bash
# Independent part 3 of codex_build_paseo; every original case runs once.
. "$(dirname "$0")/cases/codex_build_paseo_setup.sh"

# Workspace archive guards (item 9). Each refusal must make no `workspace archive` call at all.
sweep_home() {
 : > "$STUB_ARGS"
 sweep_out=$(ROUTING_KIT_HOME="$home" bash -c 'set -uo pipefail; . "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; codex_paseo_sweep' _ "$BIN" 2>&1)
}
export STUB_WS_LIST=two
invoke "$T/repo" two-workspaces
unset STUB_WS_LIST
label='two workspaces on the same tree: none archived, agent archived, left pending'
if [ "$code" -eq 0 ] && [ -f "$run/wt/NEW.txt" ] && grep -q '^+++ b/NEW.txt' "$run/build.patch" && ! grep -q '^workspace archive' "$STUB_ARGS" && grep -qx 'archive agent-from-paseo-762' "$STUB_ARGS" &&
 printf '%s\n' "$out" | grep -q 'workspace not archived: workspace lookup found 2 matches' &&
 printf '%s\n' "$out" | grep -q 'agent archived=true; workspace archived=false' &&
 jq -e '.archived == true and .workspace_archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='ambiguous workspace still ends with the patch contract line'
if printf '%s\n' "$out" | tail -1 | grep -q "exit=0 patch=$run/build.patch result="; then pass; else fail "$label"; fi
# The run never saw its own workspace: an empty list proves nothing about who is in the tree, so
# the tree stays and the run is pending (the owner's helper did the same on 0 matches).
export STUB_WS_LIST=none
invoke "$T/repo" no-workspace
unset STUB_WS_LIST
label='no workspace ever listed for the tree: tree kept, run pending'
if [ "$code" -eq 0 ] && ! grep -q '^workspace archive' "$STUB_ARGS" && [ -f "$run/wt/NEW.txt" ] && [ -s "$run/build.patch" ] &&
 printf '%s\n' "$out" | grep -q 'workspace lookup found 0 matches' &&
 jq -e '.workspace == "" and .workspace_archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export STUB_WS_GONE_LATER=yes
invoke "$T/repo" workspace-closed
unset STUB_WS_GONE_LATER
label='recorded workspace already closed at the finish: tree deleted, nothing to archive, run done'
if [ "$code" -eq 0 ] && ! grep -q '^workspace archive' "$STUB_ARGS" && [ ! -d "$run/wt" ] && [ -s "$run/build.patch" ] &&
 jq -e '.workspace == "workspace-762" and .archived == true and .workspace_archived == false and .cleanup == "done"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# The agent rewrote the tree's git metadata: the patch is saved, the tree stays, no workspace is
# archived, and the last line says why (the owner's helper refused the same way).
for shape in cfgworktree gsymlink badcommondir gitfile; do
 export STUB_SHAPE=$shape
 invoke "$T/repo" "meta-$shape"
 unset STUB_SHAPE
 label="changed git metadata ($shape): patch saved, tree kept, workspace not archived, pending"
 if grep -q '^+++ b/NEW.txt' "$run/build.patch" 2>/dev/null && [ -f "$run/wt/NEW.txt" ] && ! grep -q '^workspace archive' "$STUB_ARGS" &&
  jq -e '.cleanup == "pending" and .workspace_archived == false and .patch_final == false' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
 label="changed git metadata ($shape): last line says so and names the tree"
 if printf '%s\n' "$out" | tail -1 | grep -qF "patch=$run/build.patch result=$run/result.md worktree=$run/wt (worktree kept: git metadata changed"; then pass; else fail "$label"; fi
done
label='stale cleanup leaves a tree with changed git metadata alone after 24 h'
touch -t 202001010000 "$run"
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_sweep_stale' _ "$BIN"
check test -f "$run/wt/NEW.txt"
sweep_home
label='sweep leaves a tree with changed git metadata alone too'
if [ -f "$run/wt/NEW.txt" ] && ! grep -q '^workspace archive' "$STUB_ARGS" && jq -e '.cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export STUB_SHAPE=commit
invoke "$T/repo" meta-commit
unset STUB_SHAPE
label='a commit made by the agent is ordinary: patch holds it, tree deleted, workspace archived'
if [ "$code" -eq 0 ] && grep -q '^+++ b/NEW.txt' "$run/build.patch" && [ ! -d "$run/wt" ] && jq -e '.cleanup == "done" and .workspace_archived == true' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
mkdir -p "$T/other-root"
export KIT_CODEX_WORKTREES_ROOT="$T/other-root"
invoke "$T/repo" outside-root
unset KIT_CODEX_WORKTREES_ROOT
label='tree outside the worktree root: workspace never archived, tree kept'
if [ "$code" -eq 0 ] && [ -f "$run/wt/NEW.txt" ] && ! grep -q '^workspace archive' "$STUB_ARGS" && grep -qx 'archive agent-from-paseo-762' "$STUB_ARGS" &&
 printf '%s\n' "$out" | grep -q 'outside the worktree root' &&
 jq -e '.archived == true and .workspace_archived == false' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export ROUTING_KIT_KEEP_RUNS=1
invoke "$T/repo" tree-left
unset ROUTING_KIT_KEEP_RUNS
label='tree still on disk: workspace never archived'
if [ "$code" -eq 0 ] && [ -d "$run/wt" ] && ! grep -q '^workspace archive' "$STUB_ARGS" &&
 printf '%s\n' "$out" | grep -q 'worktree folder still exists'; then pass; else fail "$label"; fi
label='tree still on disk: the manifest says pending (tried again later), never done'
check jq -e '.cleanup == "pending"' "$run/manifest.json"
export STUB_WS_CHANGED=yes
invoke "$T/repo" changed-workspace
unset STUB_WS_CHANGED
label='a different workspace on the tree than at the start is not archived and its tree stays'
if [ "$code" -eq 0 ] && [ -f "$run/wt/NEW.txt" ] && jq -e '.cleanup == "pending"' "$run/manifest.json" >/dev/null && jq -e '.workspace == "workspace-762" and .workspace_archived == false' "$run/manifest.json" >/dev/null &&
 ! grep -q '^workspace archive' "$STUB_ARGS" && printf '%s\n' "$out" | grep -q 'different workspace'; then pass; else fail "$label"; fi
# A failed workspace archive is said, left pending, and finished by the next run's sweep.
export STUB_WS_ARCHIVE_FAIL=yes
invoke "$T/repo" workspace-archive-error
unset STUB_WS_ARCHIVE_FAIL
label='failed workspace archive is reported and left pending'
if [ "$code" -eq 0 ] && [ -s "$run/build.patch" ] && [ ! -d "$run/wt" ] &&
 printf '%s\n' "$out" | grep -q 'workspace not archived: paseo workspace archive failed' &&
 jq -e '.archived == true and .workspace_archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# Finding 2: after the tree is gone the saved patch is final. A folder that appears at the same
# path later is not this build's work: it is never staged, and the patch stays byte for byte.
cp "$run/build.patch" "$T/final.patch"
mkdir -p "$run/wt/nested/.git"; echo later > "$run/wt/later.txt"
export STUB_WS_ARCHIVE_FAIL=yes
sweep_home
unset STUB_WS_ARCHIVE_FAIL
label='sweep keeps the final patch when a folder with a nested repo reappears'
if cmp -s "$T/final.patch" "$run/build.patch" && [ -f "$run/wt/later.txt" ] && ! grep -q '^workspace archive' "$STUB_ARGS"; then pass; else fail "$label"; fi
rm -rf "$run/wt"; mkdir -p "$run/wt"; echo original > "$run/wt/a.txt"; echo later > "$run/wt/later.txt"
sweep_home
label='sweep keeps the final patch when a clean folder reappears'
if cmp -s "$T/final.patch" "$run/build.patch" && [ -f "$run/wt/a.txt" ] && ! grep -q '^workspace archive' "$STUB_ARGS"; then pass; else fail "$label"; fi
label='manifest records that the patch is final'
check jq -e '.patch_final == true' "$run/manifest.json"
# Re-review 2: no patch holds what is in a folder that reappeared, so the run stays pending and
# the generic stale cleanup never deletes that folder, however old the run is.
label='run with a reappeared folder stays pending'
check jq -e '.cleanup == "pending"' "$run/manifest.json"
label='stale cleanup leaves a reappeared folder alone after 24 h'
touch -t 202001010000 "$run"
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_sweep_stale' _ "$BIN"
check test -f "$run/wt/later.txt"
rm -rf "$run/wt"
# Re-review 1: a pending manifest written before patch_final existed cannot say whether a folder
# at the tree path is the build's own. Its saved patch is final: never staged again, never replaced.
export STUB_WS_ARCHIVE_FAIL=yes
invoke "$T/repo" old-manifest
unset STUB_WS_ARCHIVE_FAIL
jq 'del(.patch_final)' "$run/manifest.json" > "$run/m.tmp" && mv "$run/m.tmp" "$run/manifest.json"
cp "$run/build.patch" "$T/final.patch"
mkdir -p "$run/wt"; echo original > "$run/wt/a.txt"; echo later > "$run/wt/later.txt"
sweep_home
label='old pending manifest: saved patch survives a sweep over a reappeared folder'
if cmp -s "$T/final.patch" "$run/build.patch" && grep -q '^+++ b/NEW.txt' "$run/build.patch"; then pass; else fail "$label"; fi
label='old pending manifest: reappeared folder is not deleted and its workspace not archived'
if [ -f "$run/wt/later.txt" ] && ! grep -q '^workspace archive' "$STUB_ARGS" && jq -e '.cleanup == "pending" and .patch_final == true' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
rm -rf "$run/wt"
sweep_home
label='old pending manifest finishes once the folder is gone, patch unchanged'
if cmp -s "$T/final.patch" "$run/build.patch" && grep -qx 'workspace archive workspace-762' "$STUB_ARGS" && jq -e '.cleanup == "done"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# A patch that was saved is never overwritten: staging the build's own tree again (it stayed
# because two workspaces had it) keeps the earlier patch beside the new one.
export STUB_STATUS=permission
invoke "$T/repo" restage
unset STUB_STATUS
export STUB_WS_LIST=two
sweep_home
unset STUB_WS_LIST
cp "$run/build.patch" "$T/first.patch"
restage_branch="kit-codex/$(basename "$run")"
label='first staging (sweep) records the branch it made with its commit'
check jq -e --arg b "$restage_branch" --arg c "$(git -C "$T/repo" rev-parse "$restage_branch")" '.branch == $b and .branch_commit == $c' "$run/manifest.json"
sweep_home
label='staging the same tree again: the branch already holds this build, the kit still created it, the record stays'
check jq -e --arg b "$restage_branch" --arg c "$(git -C "$T/repo" rev-parse "$restage_branch")" '.branch == $b and .branch_commit == $c' "$run/manifest.json"
label='staging the same tree again leaves one patch and no copy'
if cmp -s "$T/first.patch" "$run/build.patch" && [ ! -e "$run/build.patch.earlier-1" ] && [ ! -d "$run/wt" ]; then pass; else fail "$label"; fi
export STUB_STATUS=permission
invoke "$T/repo" restage-changed
unset STUB_STATUS
export STUB_WS_LIST=two
sweep_home
unset STUB_WS_LIST
cp "$run/build.patch" "$T/first.patch"
echo more > "$run/wt/MORE.txt"; rm -f "$run/wt/NEW.txt"
sweep_home
label='staging a changed tree again keeps the earlier patch beside the new one'
if cmp -s "$T/first.patch" "$run/build.patch.earlier-1" && grep -q '^+++ b/MORE.txt' "$run/build.patch" && ! grep -q 'NEW.txt' "$run/build.patch" &&
 jq -e --arg p "$run/build.patch" '.cleanup == "done" and .patch == $p' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# Review B1: the manifest's branch is the one that holds the final checked patch. The branch of
# the first staging is not moved; the changed result gets the next name.
first_branch="kit-codex/$(basename "$run")"
label='manifest branch holds the final patch after the tree was staged again'
final_branch=$(jq -r '.branch' "$run/manifest.json")
if [ "$final_branch" = "$first_branch-2" ] && [ "$(git -C "$T/repo" show "$final_branch:MORE.txt" 2>/dev/null)" = more ] &&
 ! git -C "$T/repo" cat-file -e "$final_branch:NEW.txt" 2>/dev/null; then pass; else fail "$label"; fi
label='the renamed branch records its own commit, not the first one'
check jq -e --arg c "$(git -C "$T/repo" rev-parse "$final_branch")" '.branch_commit == $c' "$run/manifest.json"
label='branch of the first staging is left as it was'
check test "$(git -C "$T/repo" show "$first_branch:NEW.txt" 2>/dev/null)" = work
# Sweep safety: the id saved in the manifest is never archived on its own word.
export STUB_STATUS=permission
invoke "$T/repo" sweep-two
unset STUB_STATUS
export STUB_WS_LIST=two
sweep_home
unset STUB_WS_LIST
label='sweep with two workspaces on the tree archives no workspace and stays pending'
if jq -e '.workspace == "workspace-762" and .workspace_archived == false and .archived == true and .cleanup == "pending"' "$run/manifest.json" >/dev/null &&
 ! grep -q '^workspace archive' "$STUB_ARGS" && [ -s "$run/build.patch" ] && [ -f "$run/wt/NEW.txt" ]; then pass; else fail "$label"; fi
sweep_home
label='sweep archives the workspace once it is the single match'
if grep -qx 'workspace archive workspace-762' "$STUB_ARGS" && [ ! -d "$run/wt" ] && [ -s "$run/build.patch" ] && jq -e '.workspace_archived == true and .cleanup == "done"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export STUB_STATUS=permission
invoke "$T/repo" sweep-other-id
unset STUB_STATUS
export STUB_WS_ID=workspace-other
sweep_home
unset STUB_WS_ID
label='sweep does not archive a workspace whose id differs from the saved one, and keeps the tree'
if ! grep -q '^workspace archive' "$STUB_ARGS" && [ -f "$run/wt/NEW.txt" ] && jq -e '.workspace == "workspace-762" and .workspace_archived == false and .archived == true' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export STUB_STATUS=permission
invoke "$T/repo" sweep-outside-root
unset STUB_STATUS
export KIT_CODEX_WORKTREES_ROOT="$T/other-root"
sweep_home
unset KIT_CODEX_WORKTREES_ROOT
label='sweep outside the worktree root archives no workspace and keeps the tree'
if ! grep -q '^workspace archive' "$STUB_ARGS" && [ -f "$run/wt/NEW.txt" ] && jq -e '.workspace_archived == false and .archived == true' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# Finding 4: without a recorded workspace id nothing proves which workspace the run made, so a
# later single occupant of the tree is never archived and the tree stays.
export STUB_WS_FIRST=two
invoke "$T/repo" sibling-later
unset STUB_WS_FIRST
label='no recorded workspace id: the later single workspace on the tree is not archived'
if [ "$code" -eq 0 ] && jq -e '.workspace == "" and .workspace_archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null &&
 ! grep -q '^workspace archive' "$STUB_ARGS" && [ -f "$run/wt/NEW.txt" ] && [ -s "$run/build.patch" ] &&
 printf '%s\n' "$out" | grep -q 'recorded no workspace id'; then pass; else fail "$label"; fi
export STUB_STATUS=permission
invoke "$T/repo" sweep-no-id
unset STUB_STATUS
jq '.workspace=""' "$run/manifest.json" > "$run/m.tmp" && mv "$run/m.tmp" "$run/manifest.json"
sweep_home
label='sweep of a manifest without a workspace id archives no workspace and keeps the tree'
if ! grep -q '^workspace archive' "$STUB_ARGS" && [ -f "$run/wt/NEW.txt" ] && [ -s "$run/build.patch" ] &&
 jq -e '.workspace_archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# Finding 5: a pending manifest is acted on only when Paseo shows exactly that agent id in exactly
# that run's tree. Anything else is a stale or foreign id and is left untouched.
export STUB_WS_ARCHIVE_FAIL=yes
invoke "$T/repo" foreign-agent
unset STUB_WS_ARCHIVE_FAIL
cp "$run/manifest.json" "$T/manifest.before"
rm -f "$STUB_WTS/agent-archived"
export STUB_AGENT_ID=foreign-agent STUB_AGENT_CWD="$T/repo"
sweep_home
unset STUB_AGENT_ID STUB_AGENT_CWD
label='sweep leaves a foreign agent behind a stale id alone (tree gone, patch saved)'
if ! grep -Eq '^(stop|archive|workspace archive) ' "$STUB_ARGS" && cmp -s "$T/manifest.before" "$run/manifest.json"; then pass; else fail "$label"; fi
export STUB_STATUS=permission
invoke "$T/repo" foreign-cwd
unset STUB_STATUS
cp "$run/manifest.json" "$T/manifest.before"
export STUB_AGENT_CWD="$T/repo"
sweep_home
unset STUB_AGENT_CWD
label='sweep leaves an agent with the right id but another cwd alone'
if ! grep -Eq '^(stop|archive|workspace archive) ' "$STUB_ARGS" && [ -f "$run/wt/NEW.txt" ] && cmp -s "$T/manifest.before" "$run/manifest.json"; then pass; else fail "$label"; fi
sweep_home
label='sweep keeps the finished run as a branch and records it'
sweep_branch="kit-codex/$(basename "$run")"
if [ "$(git -C "$T/repo" show "$sweep_branch:NEW.txt" 2>/dev/null)" = work ] && jq -e --arg b "$sweep_branch" '.branch == $b' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='sweep finishes the same run once id and cwd match'
if grep -qx 'stop agent-from-paseo-762' "$STUB_ARGS" && [ ! -d "$run/wt" ] && grep -q '^+++ b/NEW.txt' "$run/build.patch" &&
 jq -e '.cleanup == "done" and .archived == true and .workspace_archived == true' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# Finding 6: "agent archived=true" needs Paseo's record to say Archived. A successful `paseo archive`
# with an unreadable record is unconfirmed: said so, recorded as not archived, left pending.
export STUB_NO_ARCHIVED_FIELD=yes
invoke "$T/repo" no-archived-field
unset STUB_NO_ARCHIVED_FIELD
label='archive without a readable Archived record is unconfirmed, not archived'
if [ "$code" -eq 0 ] && grep -qx 'archive agent-from-paseo-762' "$STUB_ARGS" && jq -e '.archived == false and .cleanup == "pending"' "$run/manifest.json" >/dev/null &&
 printf '%s\n' "$out" | grep -q 'agent archived=unconfirmed' && ! printf '%s\n' "$out" | grep -q 'agent archived=true'; then pass; else fail "$label"; fi
sweep_home
label='sweep confirms the archive once the record is readable'
check jq -e '.archived == true and .cleanup == "done"' "$run/manifest.json"
# 8.1b3 item 3: the sweep leaves a run alone when its repo or its tree is under a temp dir, the
# same rule as the refusal at the start. "Alone" means not one Paseo call and the same manifest.
export STUB_STATUS=permission
invoke "$T/repo" sweep-temp-repo
unset STUB_STATUS
jq '.repo="/tmp/kit-test-no-such-repo"' "$run/manifest.json" > "$run/m.tmp" && mv "$run/m.tmp" "$run/manifest.json"
cp "$run/manifest.json" "$T/manifest.before"
sweep_home
label='sweep leaves a pending run with a temp-dir repo alone'
if [ ! -s "$STUB_ARGS" ] && [ -f "$run/wt/NEW.txt" ] && [ ! -f "$run/build.patch" ] && cmp -s "$T/manifest.before" "$run/manifest.json"; then pass; else fail "$label"; fi
jq --arg r "$T/repo" '.repo=$r' "$run/manifest.json" > "$run/m.tmp" && mv "$run/m.tmp" "$run/manifest.json"
cp "$run/manifest.json" "$T/manifest.before"
old_tmp=${TMPDIR:-/tmp}
export TMPDIR="$home"
sweep_home
export TMPDIR="$old_tmp"
label='sweep leaves a pending run with a tree under TMPDIR alone'
if [ ! -s "$STUB_ARGS" ] && [ -f "$run/wt/NEW.txt" ] && cmp -s "$T/manifest.before" "$run/manifest.json"; then pass; else fail "$label"; fi
sweep_home
label='the same run is finished once neither path is under a temp dir'
if [ ! -d "$run/wt" ] && [ -s "$run/build.patch" ] && jq -e '.cleanup == "done"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export STUB_STATUS=permission TEST_HOME_TMP=yes
invoke "$T/repo" sweep-temp-tree
unset STUB_STATUS TEST_HOME_TMP
cp "$run/manifest.json" "$T/manifest.before"
sweep_home
label='sweep leaves a pending run with a tree under the system temp dir alone'
if [ ! -s "$STUB_ARGS" ] && [ -f "$run/wt/NEW.txt" ] && [ ! -f "$run/build.patch" ] && cmp -s "$T/manifest.before" "$run/manifest.json"; then pass; else fail "$label"; fi
# The same rule at the finish: a run whose tree is under a temp dir keeps its tree where it is and
# its workspace open; the patch is saved and the last line says why.
export TEST_HOME_TMP=yes
invoke "$T/repo" finish-temp-tree
unset TEST_HOME_TMP
label='finish under a temp dir: patch saved, tree kept in place, workspace not archived, pending'
if [ "$code" -eq 0 ] && grep -q '^+++ b/NEW.txt' "$run/build.patch" && [ -f "$run/wt/NEW.txt" ] && [ ! -e "$home/retained" ] &&
 ! grep -q '^workspace archive' "$STUB_ARGS" && jq -e '.cleanup == "pending" and .workspace_archived == false and .patch_final == false' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='finish under a temp dir: last line says so and names the tree'
if printf '%s\n' "$out" | tail -1 | grep -qF "result=$run/result.md worktree=$run/wt (worktree kept: repo or worktree is under a temp dir"; then pass; else fail "$label"; fi

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
