#!/bin/bash
# Independent part 1 of codex_build_paseo; every original case runs once.
. "$(dirname "$0")/cases/codex_build_paseo_setup.sh"

invoke "$T/repo" success
label='paseo run completes successfully'; check test "$code" -eq 0
label='paseo argv uses only the scrubbed export without a source worktree'
if grep -F -- "--cwd $run/wt " "$STUB_ARGS" >/dev/null &&
 ! grep -F -- "$T/repo" "$STUB_ARGS" >/dev/null &&
 ! grep -E -- '--worktree-|--new-branch|--base ' "$STUB_ARGS" >/dev/null; then pass; else fail "$label"; fi
label='paseo run uses full-access mode'; check grep -E '^run .*--mode full-access( |$)' "$STUB_ARGS"
label='finished agent archived'; check grep -qx 'archive agent-from-paseo-762' "$STUB_ARGS"
label='run directory contains build.patch with generated change'; check grep -q '^+++ b/NEW.txt' "$run/build.patch" 2>/dev/null
label='workspace discovered from workspace list'; check jq -e '.workspace == "workspace-762"' "$run/manifest.json"
label='single truthful archive report'; check test "$(printf '%s\n' "$out" | grep -c 'archived=false')" -eq 0
label='separator stripped from nonempty result'; check test "$(cat "$run/result.md")" = 'stub final message'
label='Paseo next appears once'; check test "$(printf '%s\n' "$out" | grep -c '^next:')" = 1
label='Paseo next immediately before exit'; check test "$(printf '%s\n' "$out" | tail -2 | head -1 | cut -c1-5)" = next:
label='run directory contains final result.md'; check grep -qx 'stub final message' "$run/result.md" 2>/dev/null
label='run directory contains manifest identifying the agent'; check jq -e '.agent == "agent-from-paseo-762"' "$run/manifest.json" 2>/dev/null
# Regression: archive takes the manifest agent id, and success is recorded
# as archived without the owner's misleading "agent not archived" warning.
label='successful archive uses manifest agent id and reports archived'
agent=$(jq -r '.agent // empty' "$run/manifest.json" 2>/dev/null)
if [ -n "$agent" ] && grep -qx "archive $agent" "$STUB_ARGS" &&
 jq -e '.archived == true' "$run/manifest.json" >/dev/null 2>&1 &&
 ! printf '%s\n' "$out" | grep -q 'agent not archived'; then pass; else fail "$label"; fi
# Items 9 and 10: the workspace is archived on a normal finish, after the tree is gone, and the
# report is true although `paseo archive` fails for the agent the workspace archive already took.
label='normal finish archives the single matching workspace by its listed id'
check grep -qx 'workspace archive workspace-762' "$STUB_ARGS"
label='workspace archived only after the exported tree was deleted'
check test "$(cat "$STUB_WTS/ws-archive-log" 2>/dev/null)" = tree-gone
label='agent archived by its workspace is reported archived, not "agent not archived"'
if printf '%s\n' "$out" | grep -q 'agent archived=true; workspace archived=true; copy deleted (build.patch saved and checked, nothing outside it)' &&
 jq -e '.archived == true and .workspace_archived == true and .cleanup == "done"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# The copy an agent worked in is deleted once its work is saved (build.patch checked, nothing outside
# it, no agent open in it), before the workspace is archived; nothing goes to retained.
label='finished copy is deleted, not retained'
if [ ! -e "$run/wt" ] && [ ! -e "$home/retained" ] && [ ! -e "$run/retained-at" ]; then pass; else fail "$label"; fi
label='copy was deleted before the workspace was archived'
check test "$(cat "$STUB_WTS/ws-archive-log" 2>/dev/null)" = tree-gone
label='report says the copy was deleted'
check grep -qF "copy deleted (build.patch saved and checked" <<EOF
$out
EOF
label='last line still names patch and result after the archive report'
if printf '%s\n' "$out" | tail -1 | grep -q "^kit-codex-build: exit=0 patch=$run/build.patch result=$run/result.md$"; then pass; else fail "$label"; fi
# 8.1b3 item 1: the checked build stays in the source repo as a branch after the tree and the
# workspace are gone, and the manifest names it. Nothing in the source checkout moves.
branch="kit-codex/$(basename "$run")"
base=$(git -C "$T/repo" rev-parse HEAD)
label='build kept as a branch in the source repo after the tree is gone'
if [ ! -d "$run/wt" ] && [ "$(git -C "$T/repo" show "$branch:NEW.txt" 2>/dev/null)" = work ] &&
 [ "$(git -C "$T/repo" rev-parse "$branch^" 2>/dev/null)" = "$base" ] &&
 [ "$(git -C "$T/repo" show "$branch:a.txt" 2>/dev/null)" = original ]; then pass; else fail "$label"; fi
label='manifest records the branch'
check jq -e --arg b "$branch" '.branch == $b' "$run/manifest.json"
# Review 2 finding 4: the manifest also records the exact commit the kit created, so that the
# housekeeping can tell the kit's own branch from a pre-existing one of the same name.
label='manifest records the commit the kit created for the branch (full hex id)'
check jq -e --arg c "$(git -C "$T/repo" rev-parse "$branch")" '.branch_commit == $c and (.branch_commit | test("^[0-9a-f]{40}([0-9a-f]{24})?$"))' "$run/manifest.json"
label='source checkout is untouched by the branch'
if [ -z "$(git -C "$T/repo" status --porcelain)" ] && [ "$(git -C "$T/repo" rev-parse HEAD)" = "$base" ] &&
 [ "$(git -C "$T/repo" symbolic-ref --short HEAD)" != "$branch" ] && [ ! -e "$T/repo/NEW.txt" ]; then pass; else fail "$label"; fi
label='output names the kept branch'
check grep -q "kit-codex-build: branch: $branch " <<EOF
$out
EOF
export KIT_CODEX_KEEP_WORKTREE=1
invoke "$T/repo" kept
unset KIT_CODEX_KEEP_WORKTREE
# 8.1b3 item 2: the last line says the worktree is kept and where, after the patch and the result.
label='KEEP_WORKTREE final line says the worktree is kept and where'
if printf '%s\n' "$out" | tail -1 | grep -qF "exit=0 patch=$run/build.patch result=$run/result.md worktree=$run/wt (worktree kept: KIT_CODEX_KEEP_WORKTREE=1)"; then pass; else fail "$label"; fi
label='keep saves patch and tree without stopping or archiving'
if [ "$code" -eq 0 ] && [ -s "$run/build.patch" ] && [ -d "$run/wt" ] && ! grep -Eq '^(stop|archive) ' "$STUB_ARGS" && jq -e '.cleanup == "kept"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='kept run older than 24 h survives the generic stale cleanup'
touch -t 202001010000 "$run"
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_sweep_stale' _ "$BIN"
if [ -f "$run/wt/NEW.txt" ] && [ -f "$run/wt/a.txt" ]; then pass; else fail "$label"; fi
# Replay a stopped pending run through the next startup sweep.
jq '.cleanup="pending" | .started="2020-01-01T00:00:00Z"' "$run/manifest.json" > "$run/m.tmp"
mv "$run/m.tmp" "$run/manifest.json"
saved=$run
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; codex_paseo_sweep' _ "$BIN" >/dev/null 2>&1
label='pending sweep salvages patch and marks done'
if [ -s "$saved/build.patch" ] && [ ! -d "$saved/wt" ] && jq -e '.cleanup == "done"' "$saved/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export STUB_NO_CHANGE=yes
invoke "$T/repo" empty
unset STUB_NO_CHANGE
label='no changes succeeds separately from failure'
if [ "$code" -eq 0 ] && [ -f "$run/build.patch" ] && [ ! -s "$run/build.patch" ]; then pass; else fail "$label"; fi
label='no changes records no branch commit'
check jq -e '.branch == "" and .branch_commit == ""' "$run/manifest.json"
label='no changes leaves no branch'
if jq -e '.branch == ""' "$run/manifest.json" >/dev/null && ! git -C "$T/repo" rev-parse -q --verify "refs/heads/kit-codex/$(basename "$run")" >/dev/null; then pass; else fail "$label"; fi
export STUB_BINARY=yes
invoke "$T/repo" binary
unset STUB_BINARY
label='binary patch survives self-check'
if [ "$code" -eq 0 ] && grep -q 'GIT binary patch' "$run/build.patch"; then pass; else fail "$label"; fi
export PASEO_WORKSPACE_ID=caller
invoke "$T/repo" ambient
unset PASEO_WORKSPACE_ID
label='ambient workspace uses explicit local export and verifies before wait'
if [ "$code" -eq 0 ] && grep -q -- '--new-workspace local' "$STUB_ARGS" && [ "$(sed -n '2p' "$STUB_ARGS")" = 'inspect agent-from-paseo-762 --json' ]; then pass; else fail "$label"; fi
export STUB_WRONG_CWD=yes
invoke "$T/repo" wrong-cwd
unset STUB_WRONG_CWD
label='wrong cwd: agent stopped, no wait, nothing archived or deleted, left pending'
if [ "$code" -ne 0 ] && ! grep -q '^wait ' "$STUB_ARGS" && grep -q '^stop ' "$STUB_ARGS" && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS" &&
 [ -d "$run/wt" ] && jq -e '.cleanup == "pending" and .archived == false' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export STUB_STATUS=error
invoke "$T/repo" failed
unset STUB_STATUS
label='failed build salvages patch and archives its agent'
if [ "$code" -ne 0 ] && [ -s "$run/build.patch" ] && grep -qx 'archive agent-from-paseo-762' "$STUB_ARGS"; then pass; else fail "$label"; fi
export STUB_INSPECT_FAIL=yes
invoke "$T/repo" inspect-error
unset STUB_INSPECT_FAIL
label='inspect failure keeps worktree and pending manifest'
if [ "$code" -ne 0 ] && ! grep -q '^archive ' "$STUB_ARGS" && [ -d "$run/wt" ] && jq -e '.cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
export STUB_RETRY=yes
invoke "$T/repo" retry
unset STUB_RETRY
label='stop retries and verifies a still running agent'
if [ "$code" -eq 0 ] && [ "$(grep -c '^stop ' "$STUB_ARGS")" -eq 2 ]; then pass; else fail "$label"; fi
export STUB_SIGNAL=yes
invoke "$T/repo" signal
unset STUB_SIGNAL
label='signal stops and archives agent and writes manifest'
if [ "$code" -ne 0 ] && grep -qx 'stop agent-from-paseo-762' "$STUB_ARGS" && jq -e '.archived == true and .cleanup == "done"' "$run/manifest.json" >/dev/null && [ -f "$run/result.md" ]; then pass; else fail "$label"; fi
# Finding 1: an interrupted run saves its edits as a checked patch before the tree goes.
label='signal during the wait saves the patch before the tree is deleted'
if [ "$code" -eq 143 ] && grep -q '^+++ b/NEW.txt' "$run/build.patch" 2>/dev/null && [ ! -d "$run/wt" ] &&
 printf '%s\n' "$out" | tail -1 | grep -q "exit=143 patch=$run/build.patch result="; then pass; else fail "$label"; fi
export STUB_SIGNAL=yes STUB_NESTED_GIT=yes
invoke "$T/repo" signal-no-patch
unset STUB_SIGNAL STUB_NESTED_GIT
label='signal with no saveable patch keeps the tree and archives nothing'
if [ "$code" -eq 143 ] && [ -f "$run/wt/NEW.txt" ] && [ ! -f "$run/build.patch" ] && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS" &&
 jq -e '.cleanup == "pending" and .archived == false and .workspace_archived == false' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
# Finding 1: the tree is the only copy of the work; without a saved patch it is never deleted.
export STUB_NESTED_GIT=yes
invoke "$T/repo" no-patch
unset STUB_NESTED_GIT
label='refused staging keeps the tree, archives nothing and stays pending'
if [ "$code" -eq 4 ] && [ -f "$run/wt/NEW.txt" ] && [ ! -f "$run/build.patch" ] && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS" &&
 jq -e '.cleanup == "pending" and .archived == false and .workspace_archived == false and .patch == ""' "$run/manifest.json" >/dev/null &&
 printf '%s\n' "$out" | grep -q 'no verified patch'; then pass; else fail "$label"; fi
label='stale cleanup leaves the unsaved tree alone after 24 h'
touch -t 202001010000 "$run"
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_sweep_stale' _ "$BIN"
check test -f "$run/wt/NEW.txt"
export STUB_ARCHIVE_FAIL=yes
invoke "$T/repo" archive-error
unset STUB_ARCHIVE_FAIL
label='archive failure is reported truthfully'
if [ "$code" -eq 0 ] && grep -q "^+++ b/NEW.txt" "$run/build.patch" && printf '%s' "$out" | grep -q "^+++ b/NEW.txt" && jq -e '.archived == false' "$run/manifest.json" >/dev/null && printf '%s' "$out" | grep -q 'agent not archived'; then pass; else fail "$label"; fi
export TEST_PROFILE=yes TEST_TRANSPORT=' '
invoke "$T/repo" profile-default
label='profile selects Paseo by default'
if [ "$code" -eq 0 ] && grep -q '^run ' "$STUB_ARGS"; then pass; else fail "$label"; fi
export TEST_TRANSPORT=--no-paseo
invoke "$T/repo" profile-optout
label='no-paseo overrides profile'
if ! grep -q '^run ' "$STUB_ARGS" && grep -q 'unexpected direct provider' "$STUB_ARGS"; then pass; else fail "$label"; fi
# The profile key "paseo" is the usage-pill flag: it no longer changes builds. Only
# codex_build_transport does, and --paseo / --no-paseo override it.
export TEST_PROFILE=pill TEST_TRANSPORT=' '
invoke "$T/repo" pill-only
label='profile "paseo": true (the pill flag) alone no longer selects Paseo'
if ! grep -q '^run ' "$STUB_ARGS" && grep -q 'unexpected direct provider' "$STUB_ARGS"; then pass; else fail "$label"; fi
export TEST_PROFILE=pill-direct
invoke "$T/repo" pill-direct
label='codex_build_transport direct stays direct even with the pill flag on'
if ! grep -q '^run ' "$STUB_ARGS" && grep -q 'unexpected direct provider' "$STUB_ARGS"; then pass; else fail "$label"; fi
export TEST_PROFILE=pill-transport
invoke "$T/repo" transport-paseo
label='codex_build_transport paseo selects Paseo with the pill flag off'
if [ "$code" -eq 0 ] && grep -q '^run ' "$STUB_ARGS"; then pass; else fail "$label"; fi
export TEST_TRANSPORT=--no-paseo
invoke "$T/repo" transport-paseo-optout
label='--no-paseo overrides codex_build_transport paseo'
if ! grep -q '^run ' "$STUB_ARGS" && grep -q 'unexpected direct provider' "$STUB_ARGS"; then pass; else fail "$label"; fi
export TEST_PROFILE=pill-direct TEST_TRANSPORT=--paseo
invoke "$T/repo" direct-paseo-flag
label='--paseo overrides codex_build_transport direct'
if [ "$code" -eq 0 ] && grep -q '^run ' "$STUB_ARGS"; then pass; else fail "$label"; fi
unset TEST_PROFILE TEST_TRANSPORT
# Reintroducing scans of either input must prevent a successful Paseo build.
for access_case in repo brief env-name; do
  repo "$T/access-$access_case"
  key="sk-""ant-api03-$(printf 'A%.0s' {1..24})"
  export TEST_BRIEF="$T/access-$access_case.md"
  printf 'create NEW.txt\n' > "$TEST_BRIEF"
  case "$access_case" in
    repo)
      printf 'API_KEY=%s\n' "$key" > "$T/access-$access_case/.env.example"
      git -C "$T/access-$access_case" add .env.example
      git -C "$T/access-$access_case" commit -qm 'add example configuration' ;;
    brief) printf 'key: %s\n' "$key" >> "$TEST_BRIEF" ;;
    env-name)
      mv "$TEST_BRIEF" "$T/.env"
      export TEST_BRIEF="$T/.env" ;;
  esac
  invoke "$T/access-$access_case" "access-$access_case"
  label="$access_case: Paseo starts and saves the build"
  if [ "$code" -eq 0 ] && grep -q '^run ' "$STUB_ARGS" && [ -s "$run/build.patch" ] && grep -q NEW.txt "$run/build.patch"; then pass; else fail "$label"; fi
  label="$access_case: no scan report is written"
  check test -z "$(find "$home" -name 'secret-scan*.txt')"
done
unset TEST_BRIEF
label='the manifest exit is a JSON number'
invoke "$T/repo" exit-number
check jq -e '.exit == 0 and (.exit | type) == "number"' "$run/manifest.json"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
