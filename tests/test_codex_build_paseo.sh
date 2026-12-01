#!/bin/bash
# Paseo behavior and scrubbed-export isolation regressions.
. "$(dirname "$0")/lib.sh"
BIN="$(cd "$(dirname "$0")/.." && pwd -P)/plugins/routing-kit/bin/kit-codex-build"
# Successful repos must be outside the forbidden system temp roots.
T=$(TMPDIR="$HOME" mktmp) || exit 1
mkdir -p "$T/bin" "$T/wts"
export STUB_ARGS="$T/args" STUB_WTS="$T/wts"
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@localhost
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@localhost
cat > "$T/bin/paseo" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_ARGS"
cmd=$1; shift
case "$cmd" in
 run)
  cwd= slug= workspace= prev=
  for a in "$@"; do
   [ "$prev" = --cwd ] && cwd=$a
   [ "$prev" = --new-workspace ] && workspace=$a
   [ "$prev" = --worktree-slug ] && slug=$a
   prev=$a
  done
  if [ "$1" = --help ]; then echo "--new-workspace <local> --cwd <path>"; exit 0; fi
  [ -z "${PASEO_WORKSPACE_ID:-}" ] || [ "$workspace" = local ] || cwd=$STUB_WTS
  wt="$STUB_WTS/${slug:-build}"
  if [ -n "$slug" ]; then
   git -C "$cwd" worktree add -q --detach "$wt" || exit 1
  else
   wt=$cwd
  fi
  [ "${STUB_NO_CHANGE:-}" = yes ] || echo work > "$wt/NEW.txt"
  # A nested repository makes the kit refuse to stage the tree: no patch can be saved.
  [ "${STUB_NESTED_GIT:-}" != yes ] || { mkdir -p "$wt/nested/.git"; echo x > "$wt/nested/.git/HEAD"; }
  [ "${STUB_BINARY:-}" != yes ] || printf 'a\000b' > "$wt/binary.dat"
  # What an agent can do to the tree's git metadata. "commit" is ordinary git use.
  case "${STUB_SHAPE:-}" in
   cfgworktree) printf '[filter "x"]\n\tclean = sh ./clean.sh\n' > "$wt/.git/config.worktree";;
   gsymlink) mv "$wt/.git" "$STUB_WTS/moved-git.$$"; ln -s "$STUB_WTS/moved-git.$$" "$wt/.git";;
   badcommondir) echo ../../x > "$wt/.git/commondir";;
   gitfile) mv "$wt/.git" "$STUB_WTS/moved-git.$$"; echo "gitdir: $STUB_WTS/moved-git.$$" > "$wt/.git";;
   commit) git -C "$wt" add NEW.txt && git -C "$wt" commit -qm 'agent commit';;
   # An agent that forges the run dir's marks: work git ignores, then "no agent was started here".
   fakemark) printf 'artifact.json\n' > "$wt/.gitignore"; echo '{"unique":"work-0815"}' > "$wt/artifact.json"
     : > "$wt/../agent-not-started"; rm -f "$wt/../agent-started";;
  esac
  # STUB_PLANT=symlink|hard: files the kit writes in the run folder after the agent ran are links to
  # other files (what an agent that can write the run folder could leave there).
  if [ -n "${STUB_PLANT:-}" ]; then
   for f in wait.json log.txt result.md continue-message.txt; do
    printf 'precious %s\n' "$f" > "$STUB_WTS/victim-$f"
    if [ "$STUB_PLANT" = hard ]; then ln "$STUB_WTS/victim-$f" "$wt/../$f"; else ln -s "$STUB_WTS/victim-$f" "$wt/../$f"; fi
   done
  fi
  [ -z "${CLAUDE_TEST_LEAK:-}" ] || exit 92
  [ "${CLAUDE_CONFIG_DIR:-}" = preserved ] || exit 92
  echo "$wt" > "$STUB_WTS/last"
  echo agent-from-paseo-762;;
 wait) jq -e '.cleanup == "pending" and .started != ""' "$(dirname "$(cat "$STUB_WTS/last")")/manifest.json" >/dev/null || exit 94
 [ "${STUB_SIGNAL:-}" != yes ] || kill -TERM "$PPID"
 [ -z "${STUB_COMMIT_SRC:-}" ] || git -C "$STUB_COMMIT_SRC" -c user.name=Test -c user.email=you@example.com commit -q --allow-empty -m 'user commit during the build'
 printf '{"status":"%s"}\n' "${STUB_STATUS:-idle}";;
 inspect)
 [ -z "${STUB_INSPECT_DELAY:-}" ] || sleep "$STUB_INSPECT_DELAY"
 # Agents of earlier runs, one record per id (see mkagent below).
 if [ -f "$STUB_WTS/agents/$1.json" ]; then cat "$STUB_WTS/agents/$1.json"; exit 0; fi
 [ "${STUB_INSPECT_OTHER_FAIL:-}" != yes ] || [ "$1" = agent-from-paseo-762 ] || exit 1
 [ "${STUB_INSPECT_FAIL:-}" != yes ] || exit 1
 # Like the real CLI, inspect answers for whatever agent the id resolves to: STUB_AGENT_ID and
 # STUB_AGENT_CWD make that a foreign agent or a foreign folder.
 agent_id=${STUB_AGENT_ID:-agent-from-paseo-762}
 agent_cwd=${STUB_AGENT_CWD:-$(cat "$STUB_WTS/last")}
 [ "${STUB_RUNNING:-}" != yes ] || { jq -n --arg id "$agent_id" --arg cwd "$agent_cwd" '{Id:$id,Status:"running",Cwd:$cwd}'; exit 0; }
 if [ "${STUB_RETRY:-}" = yes ] && grep -q '^stop ' "$STUB_ARGS" && [ "$(grep -c '^stop ' "$STUB_ARGS")" -lt 2 ]; then
   echo '{"Status":"running"}'; exit 0
 fi
 archived=false; [ ! -f "$STUB_WTS/agent-archived" ] || archived=true
 if [ "${STUB_NO_ARCHIVED_FIELD:-}" = yes ]; then
  jq -n --arg id "$agent_id" --arg cwd "$agent_cwd" '{Id:$id,Cwd:$cwd,Status:"idle",PendingPermissions:[]}'; exit 0
 fi
 jq -n --arg id "$agent_id" --arg cwd "${STUB_WRONG_CWD:+/wrong}${STUB_WRONG_CWD:-$agent_cwd}" --argjson archived "$archived" \
  '{Id:$id,Cwd:$cwd,Status:(if $archived then "closed" else "idle" end),Archived:$archived,PendingPermissions:[]}' ;;
 logs) echo '---'; [ "${STUB_EMPTY_LOG:-}" = yes ] || echo 'stub final message';;
 stop) exit 0;;
 send) [ "${STUB_SEND_OK:-}" = yes ] || exit 91; exit 0;;
 # Like the real CLI: archiving an agent that is already archived is an error.
 archive)
  if [ -f "$STUB_WTS/agents/$1.json" ]; then
   jq -e '.Archived != true' "$STUB_WTS/agents/$1.json" >/dev/null || exit 1
   jq '.Archived = true | .Status = "closed"' "$STUB_WTS/agents/$1.json" > "$STUB_WTS/agents/$1.tmp" && mv "$STUB_WTS/agents/$1.tmp" "$STUB_WTS/agents/$1.json"
   exit 0
  fi
  [ "${STUB_ARCHIVE_FAIL:-}" != yes ] || exit 1
  [ ! -f "$STUB_WTS/agent-archived" ] || { echo 'already archived' >&2; exit 1; }
  : > "$STUB_WTS/agent-archived";;
 ls)
  # With --label paseo.parent-agent-id=ID: that agent's open children (one file per parent).
  parent=
  for a in "$@"; do case "$a" in paseo.parent-agent-id=*) parent=${a#paseo.parent-agent-id=};; esac; done
  if [ -n "$parent" ]; then
   if [ -f "$STUB_WTS/children-$parent.json" ]; then cat "$STUB_WTS/children-$parent.json"; else echo '[]'; fi
   exit 0
  fi
  [ "${STUB_LS_FAIL:-}" != yes ] || exit 1
  if [ "${STUB_OTHER_IN_TREE:-}" = yes ]; then
   jq -n --arg cwd "$(cat "$STUB_WTS/last")" '[{id:"agent-from-paseo-762",status:"idle",cwd:$cwd},{id:"someone-in-the-tree",status:"running",cwd:$cwd}]'
   exit 0
  fi
  echo "${STUB_LS:-[]}";;
 workspace)
  case "$1" in
   ls)
    [ "${STUB_WS_LS_FAIL:-}" != yes ] || exit 1
    id=workspace-762
    # STUB_WS_CHANGED: a different workspace has the cwd from the second listing on.
    [ "${STUB_WS_CHANGED:-}" != yes ] || [ "$(grep -c '^workspace ls' "$STUB_ARGS")" -lt 2 ] || id=workspace-other
    [ -z "${STUB_WS_ID:-}" ] || id=$STUB_WS_ID
    # STUB_WS_GONE_LATER: the workspace is listed once, at the start, and closed after that.
    if [ "${STUB_WS_GONE_LATER:-}" = yes ] && [ "$(grep -c '^workspace ls' "$STUB_ARGS")" -ge 2 ]; then echo '[]'; exit 0; fi
    # STUB_WS_FIRST=two: two workspaces on the first listing, afterwards only the sibling.
    if [ "${STUB_WS_FIRST:-}" = two ]; then
     if [ "$(grep -c '^workspace ls' "$STUB_ARGS")" -lt 2 ]; then
      jq -n --arg cwd "$(cat "$STUB_WTS/last")" '[{workspaceId:"workspace-762",cwd:$cwd},{workspaceId:"workspace-sibling",cwd:$cwd}]'
     else
      jq -n --arg cwd "$(cat "$STUB_WTS/last")" '[{workspaceId:"workspace-sibling",cwd:$cwd}]'
     fi
     exit 0
    fi
    if [ -f "$STUB_WTS/ws-archived" ] || [ "${STUB_WS_LIST:-one}" = none ]; then echo '[]'
    elif [ "${STUB_WS_LIST:-one}" = two ]; then
     jq -n --arg cwd "$(cat "$STUB_WTS/last")" --arg id "$id" '[{workspaceId:$id,cwd:$cwd},{workspaceId:"workspace-sibling",cwd:$cwd}]'
    else
     jq -n --arg cwd "$(cat "$STUB_WTS/last")" --arg id "$id" '[{workspaceId:"workspace-elsewhere",cwd:($cwd + "/sub")},{workspaceId:$id,cwd:$cwd}]'
    fi;;
   # Like the real CLI: archiving a workspace archives the agents it owns.
   archive)
    [ "${STUB_WS_ARCHIVE_FAIL:-}" != yes ] || exit 1
    wt=$(cat "$STUB_WTS/last")
    if [ -e "$wt" ] || [ -L "$wt" ]; then echo tree-present >> "$STUB_WTS/ws-archive-log"; else echo tree-gone >> "$STUB_WTS/ws-archive-log"; fi
    : > "$STUB_WTS/ws-archived"
    [ "${STUB_ARCHIVE_FAIL:-}" = yes ] || : > "$STUB_WTS/agent-archived";;
  esac;;
 *) exit 91;;
esac
STUB
for provider in codex claude agy; do
 cat > "$T/bin/$provider" <<'STUB'
#!/bin/bash
printf 'unexpected direct provider: %s\n' "$0" >> "$STUB_ARGS"
exit 93
STUB
 done
chmod +x "$T/bin/"*
export PATH="$T/bin:/usr/bin:/bin"
repo() {
 mkdir -p "$1"
 git -C "$1" init -q
 echo original > "$1/a.txt"
 git -C "$1" add a.txt
 git -C "$1" commit -qm init
}
export CLAUDE_TEST_LEAK=remove CLAUDE_CONFIG_DIR=preserved
repo "$T/repo"
echo 'create NEW.txt' > "$T/brief.md"
invoke() {
 : > "$STUB_ARGS"
 rm -f "$STUB_WTS/agent-archived" "$STUB_WTS/ws-archived" "$STUB_WTS/ws-archive-log"
 # The kit home is outside the temp roots too: the sweep leaves runs under a temp dir alone.
 # TEST_HOME_TMP=yes puts it under the system temp dir.
 if [ "${TEST_HOME_TMP:-}" = yes ]; then home=$(mktmp); else home=$(TMPDIR="$HOME" mktmp); fi
 [ "${TEST_PROFILE:-}" != broken ] || echo broken > "$home/profile.json"
 [ "${TEST_PROFILE:-}" != yes ] || echo '{"codex_build_transport":"paseo"}' > "$home/profile.json"
 [ "${TEST_PROFILE:-}" != pill ] || echo '{"paseo":true}' > "$home/profile.json"
 [ "${TEST_PROFILE:-}" != pill-direct ] || echo '{"paseo":true,"codex_build_transport":"direct"}' > "$home/profile.json"
 [ "${TEST_PROFILE:-}" != pill-transport ] || echo '{"paseo":false,"codex_build_transport":"paseo"}' > "$home/profile.json"
 out=$(env ROUTING_KIT_HOME="$home" ${TEST_ENV:-} "$BIN" ${TEST_TRANSPORT:---paseo} --repo "$1" --name "$2" --brief "${TEST_BRIEF:-$T/brief.md}" ${TEST_OPTIONS:-} 2>&1)
 code=$?
 run=$(find "$home/runs" -name manifest.json -print 2>/dev/null | head -1)
 run=${run%/manifest.json}
}
check() { if "$@"; then pass; else fail "$label"; fi; }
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
# The open-agent check also runs when the run's workspace is no longer listed: an open child agent
# keeps the copy (retained, not deleted).
export STUB_WS_GONE_LATER=yes
echo '[{"id":"unrecorded-child","status":"running"}]' > "$STUB_WTS/children-agent-from-paseo-762.json"
invoke "$T/repo" gone-workspace-child
rm -f "$STUB_WTS/children-agent-from-paseo-762.json"
unset STUB_WS_GONE_LATER
label='workspace no longer listed but a child agent is open: the copy is retained, not deleted'
check test "$(cat "$home/retained/$(basename "$run")/NEW.txt" 2>/dev/null)" = work
# A commit in the source repo while the agent works must not break staging: BASE is fetched by id.
repo "$T/moving"
export STUB_COMMIT_SRC="$T/moving"
invoke "$T/moving" commit-during
unset STUB_COMMIT_SRC
label='a commit in the source repo during the build: the patch is still made and checked'
if [ "$code" -eq 0 ] && grep -q '^+++ b/NEW.txt' "$run/build.patch" && jq -e '.cleanup == "done"' "$run/manifest.json" >/dev/null &&
 [ "$(git -C "$T/moving" log --oneline | wc -l | tr -d ' ')" -ge 2 ]; then pass; else fail "$label"; fi
# The extra head copy: a signal while it is being cloned leaves none behind, and a later run's sweep
# removes one older than a day.
repo "$T/bigrepo"
( cd "$T/bigrepo" && i=0 && while [ "$i" -lt 12000 ]; do printf 'file %s\n' "$i" > "f$i.txt"; i=$((i + 1)); done && git add -A && git commit -qm many )
hh=$(TMPDIR="$HOME" mktmp)
: > "$STUB_ARGS"
env ROUTING_KIT_HOME="$hh" "$BIN" --paseo --repo "$T/bigrepo" --name sigclone --brief "$T/brief.md" >/dev/null 2>&1 &
bpid=$!
seen=no
for ((w=0; w<2000; w++)); do
  if ls -d "$hh"/head-* >/dev/null 2>&1; then seen=yes; kill -TERM "$bpid" 2>/dev/null; break; fi
  sleep 0.005
done
wait "$bpid" 2>/dev/null
label='the head copy was seen while it was being made (the signal hit the clone)'
check test "$seen" = yes
label='a signal during the clone leaves no head copy behind'
check test -z "$(ls -d "$hh"/head-* 2>/dev/null)"
mkdir -p "$hh/head-OLD123" "$hh/head-NEW456"
touch -t 202001010000 "$hh/head-OLD123"
env ROUTING_KIT_HOME="$hh" "$BIN" --paseo --repo "$T/repo" --name headsweep --brief "$T/brief.md" >/dev/null 2>&1
label='a later run removes a head copy older than a day and leaves a young one'
check test ! -e "$hh/head-OLD123" -a -d "$hh/head-NEW456"
export STUB_EMPTY_LOG=yes
invoke "$T/repo" empty-log
unset STUB_EMPTY_LOG
label='empty final message gets fallback'
check grep -q 'no final message' "$run/result.md"
export TEST_OPTIONS='--timeout 7'
invoke "$T/repo" custom-timeout
unset TEST_OPTIONS
label='custom timeout reaches Paseo'
check grep -q -- '--timeout 7 --json' "$STUB_ARGS"
export STUB_STATUS=permission
invoke "$T/repo" permission
unset STUB_STATUS
label='permission leaves agent and export running with pending manifest'
if [ "$code" -eq 6 ] && ! grep -q '^stop\|^archive' "$STUB_ARGS" && [ -d "$run/wt" ] && jq -e '.cleanup == "pending" and .exit == 6' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='permission wait names the kept worktree on the last line'
if printf '%s\n' "$out" | tail -1 | grep -qF "result=$run/result.md worktree=$run/wt (worktree kept: waiting on a permission)"; then pass; else fail "$label"; fi
label='permission note and final contract'
if grep -q 'waiting on a permission' "$run/result.md" && printf '%s\n' "$out" | tail -1 | grep -q 'exit=6 patch= result='; then pass; else fail "$label"; fi
export STUB_STATUS=timeout
invoke "$T/repo" timeout
unset STUB_STATUS
label='timeout saves edits and exits 124'
if [ "$code" -eq 124 ] && [ -s "$run/build.patch" ] && grep -q 'timed out' "$run/result.md"; then pass; else fail "$label"; fi
label='timeout stops and final line names patch'
if grep -q '^stop ' "$STUB_ARGS" && printf '%s\n' "$out" | tail -1 | grep -q "patch=$run/build.patch"; then pass; else fail "$label"; fi
label='manifest records lifecycle and full log'
if jq -e '.started != "" and .ended != "" and .worktree != "" and .cleanup != "" and .exit == 124' "$run/manifest.json" >/dev/null && [ -s "$run/log.txt" ]; then pass; else fail "$label"; fi
for opts in '--timeout 0' '--no-paseo --timeout 60'; do
 export TEST_OPTIONS="$opts"
 invoke "$T/repo" invalid-timeout
 label="reject invalid timeout: $opts"; check test "$code" -eq 2
done
unset TEST_OPTIONS
export STUB_STATUS=timeout STUB_RUNNING=yes
invoke "$T/repo" unconfirmed
unset STUB_STATUS STUB_RUNNING
label='unconfirmed timeout preserves tree without patch or archive'
if [ "$code" -eq 124 ] && [ -d "$run/wt" ] && [ ! -f "$run/build.patch" ] && ! grep -q '^archive ' "$STUB_ARGS" && jq -e '.cleanup == "pending"' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='stale sweep preserves pending run'
touch -t 202001010000 "$run"
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_sweep_stale' _ "$BIN"
check test -d "$run/wt"
export TEST_PROFILE=broken
invoke "$T/repo" broken-profile
unset TEST_PROFILE
label='malformed profile has clear warning without jq error'
if printf '%s' "$out" | grep -q 'cannot read profile' && ! printf '%s' "$out" | grep -q 'parse error'; then pass; else fail "$label"; fi
echo dirty >> "$T/repo/a.txt"
invoke "$T/repo" dirty
label='dirty tree builds from HEAD with a warning'
if [ "$code" -eq 0 ] && [ -s "$run/build.patch" ] && ! grep -q dirty "$run/build.patch" && printf '%s\n' "$out" | grep -Ei 'dirty|clean' >/dev/null; then pass; else fail "$label"; fi
# Each forbidden root is a separate case. For /var/folders use a real
# writable descendant provided by macOS, rather than attempting root writes.
for root in /tmp "$T/custom-temp" /var/folders; do
 mkdir -p "$T/custom-temp"
 case "$root" in
  /var/folders) target=$(mktmp);;
  *) target=$(TMPDIR="$root" mktmp);;
 esac
 repo "$target"
 old_tmp=${TMPDIR:-/tmp}
 [ "$root" = "$T/custom-temp" ] && export TMPDIR="$root"
 invoke "$target" forbidden
 export TMPDIR="$old_tmp"
 label="repo under $root refused with temp-repo diagnostic"
 if [ "$code" -eq 2 ] && [ ! -s "$STUB_ARGS" ] && printf '%s\n' "$out" | grep -Ei 'refus.*temp|temp.*refus' >/dev/null; then pass; else fail "$label"; fi
done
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
stale_home=$(TMPDIR="$HOME" mktmp)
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
# ---- Fix round: one finalization path, no lost state ----
file_mode() { test_mode "$1"; }
nlinks() { test_nlinks "$1"; }
sweep_state() { # the tree stayed, nothing moved, nothing archived, the run is pending and records no reason
 [ -f "$run/wt/NEW.txt" ] && [ ! -e "$home/retained/$(basename "$run")" ] && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS" &&
  jq -e '.cleanup == "pending" and (has("kept_why") | not) and (has("cleanup_step") | not)' "$run/manifest.json" >/dev/null
}
second_run() { # NAME HOURS-SINCE-ENDED HOURS-SINCE-STARTED: a copy of the current run as another run with its own agent
 local d=$home/runs/m3-$1
 mkdir -p "$d" "$STUB_WTS/agents"
 cp -R "$run/wt" "$d/wt"
 jq --arg a "second-$1" --arg wt "$d/wt" --arg e "$(hours_ago "$2")" --arg s "$(hours_ago "$3")" \
  '.agent=$a | .worktree=$wt | .ended=$e | .started=$s | .cleanup="pending"' "$run/manifest.json" > "$d/manifest.json"
 mkagent "second-$1" "$d/wt" idle '[]'
 second=$d
}

# Finding 4: the tree is not moved before the checks that say nobody else uses it.
nopatch_run own-ws-other
age_run 25 26
STUB_WS_ID=workspace-other sweep_home
label='old unpatched run, another workspace has the tree: nothing moves, run stays pending'
check sweep_state
nopatch_run own-ws-none
age_run 25 26
jq '.workspace = ""' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
sweep_home
label='old unpatched run that recorded no workspace id: nothing moves, run stays pending'
check sweep_state
nopatch_run own-ws-unreadable
age_run 25 26
STUB_WS_LS_FAIL=yes sweep_home
label='old unpatched run, workspace list unreadable: nothing moves, run stays pending'
check sweep_state
nopatch_run own-sibling
age_run 25 26
STUB_OTHER_IN_TREE=yes sweep_home
label='old unpatched run, another agent works in the tree: nothing moves, run stays pending'
check sweep_state
nopatch_run own-ls-unreadable
age_run 25 26
STUB_LS_FAIL=yes sweep_home
label='old unpatched run, agent list unreadable: nothing moves, run stays pending'
check sweep_state
nopatch_run own-child
age_run 25 26
echo '[{"id":"a-child","status":"running"}]' > "$STUB_WTS/children-agent-from-paseo-762.json"
sweep_home
rm -f "$STUB_WTS/children-agent-from-paseo-762.json"
label='old unpatched run with an open child agent: nothing moves, run stays pending'
check sweep_state
nopatch_run own-ok
age_run 25 26
sweep_home
label='the same run with every check passing: tree moved, workspace then agent archived, done'
if [ ! -e "$run/wt" ] && [ -f "$home/retained/$(basename "$run")/NEW.txt" ] && jq -e '.cleanup == "done" and (has("cleanup_step") | not)' "$run/manifest.json" >/dev/null &&
 [ "$(grep -n '^workspace archive' "$STUB_ARGS" | cut -d: -f1)" -lt "$(grep -n '^archive ' "$STUB_ARGS" | cut -d: -f1)" ]; then pass; else fail "$label"; fi

# Finding 5: staging.stderr and result.md are never written through a link.
nopatch_run link-stderr
echo precious > "$T/victim"
rm -f "$run/staging.stderr"; ln -s "$T/victim" "$run/staging.stderr"
sweep_home
label='a symlink at staging.stderr: its target is not written'
check test "$(cat "$T/victim")" = precious
label='a symlink at staging.stderr is replaced by a regular file with the reason'
if [ -f "$run/staging.stderr" ] && [ ! -L "$run/staging.stderr" ] && [ -s "$run/staging.stderr" ] && [ "$(cat "$run/staging.stderr")" != precious ]; then pass; else fail "$label"; fi
label='staging leaves no temp file in the run folder'
check test "$(ls "$run" | grep -c '^staging.stderr\.')" = 0
nopatch_run hard-stderr
echo precious > "$T/victim2"
rm -f "$run/staging.stderr"; ln "$T/victim2" "$run/staging.stderr"
sweep_home
label='a hard link at staging.stderr: the other name keeps its content'
check test "$(cat "$T/victim2")" = precious
label='a hard link at staging.stderr is replaced by a file of its own with the reason'
if [ "$(nlinks "$run/staging.stderr")" = 1 ] && [ -s "$run/staging.stderr" ] && [ "$(cat "$run/staging.stderr")" != precious ]; then pass; else fail "$label"; fi
nopatch_run link-result
printf 'agent text\n' > "$T/victim3"
rm -f "$run/result.md"; ln -s "$T/victim3" "$run/result.md"
sweep_home
label='a symlink at result.md: the target is not appended to, and the link is left'
if [ "$(cat "$T/victim3")" = 'agent text' ] && [ -L "$run/result.md" ]; then pass; else fail "$label"; fi
nopatch_run hard-result
printf 'agent text\n' > "$run/result.md"; ln "$run/result.md" "$T/victim4"
sweep_home
label='a hard-linked result.md: the other name is not appended to'
check test "$(cat "$T/victim4")" = 'agent text'
nopatch_run plain-result
printf 'agent text\n' > "$run/result.md"; chmod 640 "$run/result.md"
sweep_home
label='a plain result.md gets the note on a new file, keeping its text and mode'
if [ "$(head -n 1 "$run/result.md")" = 'agent text' ] && grep -qF -- "no build.patch could be saved: $(head -n 1 "$run/staging.stderr")" "$run/result.md" && [ "$(file_mode "$run/result.md")" = 640 ] && [ "$(nlinks "$run/result.md")" = 1 ]; then pass; else fail "$label"; fi

# Finding 7: one young unpatched run does not stop the sweep, and its state does not leak to the next.
nopatch_run abort-first
age_run 1 2
second_run old-second 25 26
sweep_home
label='young unpatched run first, old one second: the second is handled'
if [ ! -e "$second/wt" ] && jq -e '.cleanup == "done" and .archived == true' "$second/manifest.json" >/dev/null && grep -qx 'archive second-old-second' "$STUB_ARGS"; then pass; else fail "$label"; fi
label='...and the young one is untouched and pending'
if [ -f "$run/wt/NEW.txt" ] && jq -e '.cleanup == "pending" and .archived == false' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='the sweep has no unbound variable of its own (export.sh has one in its staging trap, not ours to fix here)'
check test -z "$(printf '%s\n' "$sweep_out" | grep -i 'unbound' | grep -v 'export.sh: scratch:')"
nopatch_run leak-first
age_run 25 26
second_run young-second 1 2
sweep_home
label='archive state of one run does not leak into the next manifest'
if jq -e '.cleanup == "done" and .archived == true' "$run/manifest.json" >/dev/null && jq -e '.cleanup == "pending" and .archived == false and .workspace_archived == false and (has("kept_why") | not)' "$second/manifest.json" >/dev/null; then pass; else fail "$label"; fi

# Finding 10: the intent is written before the move, and a completed move is resumed, never "gone".
mv_cmd='. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_cleanup "$2" "$3"'
nopatch_run crash-after-move
age_run 25 26
reason='kit-codex-build (Paseo): no verified patch after 24 h; kept: no build.patch saved (nested repository)'
ROUTING_KIT_HOME="$home" bash -c "$mv_cmd" _ "$BIN" "$run" "$reason" >/dev/null 2>&1
jq --arg w "$reason" '.cleanup_step = "retaining" | .kept_why = $w' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
: > "$STUB_ARGS"
sweep_home
label='moved but not recorded: the next sweep resumes (done, reason kept, not gone)'
if [ ! -e "$run/wt" ] && jq -e --arg w "$reason" '.cleanup == "done" and .kept_why == $w and (has("cleanup_step") | not)' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='the resumed run archives its agent and workspace'
if grep -qx 'archive agent-from-paseo-762' "$STUB_ARGS" && grep -qx 'workspace archive workspace-762' "$STUB_ARGS" && jq -e '.archived == true and .workspace_archived == true' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
nopatch_run moved-no-intent
age_run 25 26
ROUTING_KIT_HOME="$home" bash -c "$mv_cmd" _ "$BIN" "$run" "$reason" >/dev/null 2>&1
sweep_home
label='a tree that is gone without a recorded intent is still marked gone, as before'
check jq -e '.cleanup == "gone"' "$run/manifest.json"
nopatch_run intent-first
age_run 25 26
rm -r "$T/kitcopy" 2>/dev/null; mkdir -p "$T/kitcopy"
cp -R "$(dirname "$BIN")/.." "$T/kitcopy/routing-kit"
mv "$T/kitcopy/routing-kit/lib/retained.py" "$T/kitcopy/routing-kit/lib/retained-real.py"
# The stand-in is inert when imported (settle imports retained: an exec at the top level looped forever)
# and gives importers the real module's names; run as a program it records the intent, then runs the real one.
cat > "$T/kitcopy/routing-kit/lib/retained.py" <<'PYEOF'
import os, sys
if __name__ == "__main__":
    if sys.argv[1] == "retain":
        open(os.environ["INTENT_SEEN"], "a").write(open(os.path.join(sys.argv[3], "manifest.json")).read())
    os.execv(sys.executable, [sys.executable, "-I", os.path.join(os.path.dirname(os.path.abspath(__file__)), "retained-real.py")] + sys.argv[1:])
else:
    import importlib.util
    _spec = importlib.util.spec_from_file_location("retained_real", os.path.join(os.path.dirname(os.path.abspath(__file__)), "retained-real.py"))
    _real = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(_real)
    globals().update({k: v for k, v in vars(_real).items() if not k.startswith("__")})
PYEOF
# One call that cannot run forever: its own process group, killed after 120 seconds (no `timeout` on stock macOS).
INTENT_SEEN="$T/intent-seen" ROUTING_KIT_HOME="$home" python3 -I - "$T/kitcopy/routing-kit/bin/kit-codex-build" <<'PYEOF' >/dev/null 2>&1
import os, signal, subprocess, sys
cmd = 'set -uo pipefail; . "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; codex_paseo_sweep'
p = subprocess.Popen(["bash", "-c", cmd, "_", sys.argv[1]], start_new_session=True)
try:
    p.wait(timeout=120)
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    p.wait()
    open(os.environ["INTENT_SEEN"] + ".timeout", "w").write("x")
PYEOF
label='the sweep with the stand-in finished within 120 seconds (it once looped forever)'
check test ! -e "$T/intent-seen.timeout"
label='the intent and the reason are in the manifest before the tree is moved'
if [ -s "$T/intent-seen" ] && jq -e '.cleanup_step == "retaining" and (.kept_why | contains("kept: no build.patch saved"))' "$T/intent-seen" >/dev/null && [ ! -e "$run/wt" ]; then pass; else fail "$label"; fi
rm -r "$T/kitcopy" 2>/dev/null; rm -f "$T/intent-seen" "$T/intent-seen.timeout"
nopatch_run intent-undone
age_run 25 26
ROUTING_KIT_KEEP_RUNS=1 sweep_home
label='a move that did not happen takes the recorded intent back'
check jq -e '.cleanup == "pending" and (has("cleanup_step") | not) and (has("kept_why") | not)' "$run/manifest.json"

# A rewritten manifest keeps the mode of the one it replaces.
nopatch_run keep-mode
chmod 640 "$run/manifest.json"
sweep_home
label='the sweep keeps the mode of the manifest it rewrites'
check test "$(file_mode "$run/manifest.json")" = 640
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; codex_paseo_update "$2" ".cleanup = \"x\""' _ "$BIN" "$run/manifest.json"
label='codex_paseo_update keeps the mode'
check test "$(file_mode "$run/manifest.json")" = 640
invoke "$T/repo" mode-fresh
label='a manifest written at the start is not private to the owner alone (umask mode, not 0600)'
check test "$(file_mode "$run/manifest.json")" = "$(printf '%o' $((0666 & ~$(umask))))"
# ---- Fix round 2 (paseo): exact branch record, unknown cwd, atomic files, crash after move ----

# Finding 4: a branch that already held this build was not created by the kit: it is recorded, with no commit.
export STUB_STATUS=permission
invoke "$T/repo" branch-foreign
unset STUB_STATUS
STUB_WS_LIST=two sweep_home
fb="kit-codex/$(basename "$run")"
label='sweep that makes the branch records its commit'
check jq -e --arg c "$(git -C "$T/repo" rev-parse "$fb")" '.branch_commit == $c' "$run/manifest.json"
jq 'del(.branch_commit) | .branch = ""' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
STUB_WS_LIST=two sweep_home
label='a branch that already held this build: recorded, but no commit (the kit did not create it)'
check jq -e --arg b "$fb" '.branch == $b and .branch_commit == ""' "$run/manifest.json"
label='a later rewrite of the manifest keeps the record'
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; codex_paseo_update "$2" ".cleanup = \"x\""' _ "$BIN" "$run/manifest.json"
check jq -e --arg b "$fb" '.branch == $b and .branch_commit == "" and .cleanup == "x"' "$run/manifest.json"

# Row 4: an agent-list entry with a valid id and no usable cwd cannot be told from one in the tree.
mkdir -p "$STUB_WTS/agents"
nopatch_run nocwd-missing
age_run 25 26
STUB_LS='[{"id":"nocwd-agent","status":"idle"}]' sweep_home
label='old unpatched run, another agent listed with no cwd: nothing moves, run stays pending'
check sweep_state
nopatch_run nocwd-empty
age_run 25 26
STUB_LS='[{"id":"nocwd-agent","status":"idle","cwd":""}]' sweep_home
label='old unpatched run, another agent listed with an empty cwd: nothing moves, run stays pending'
check sweep_state
nopatch_run nocwd-inside
age_run 25 26
mkagent nocwd-agent "$run/wt/sub" idle '[]'
STUB_LS='[{"id":"nocwd-agent","status":"idle"}]' sweep_home
label='no cwd in the list, inspect shows it inside the tree: nothing moves'
check sweep_state
nopatch_run nocwd-outside
age_run 25 26
mkagent nocwd-agent /somewhere/else idle '[]'
STUB_LS='[{"id":"nocwd-agent","status":"idle"}]' sweep_home
label='no cwd in the list, inspect shows it outside the tree: the tree is moved'
if [ ! -e "$run/wt" ] && [ -f "$home/retained/$(basename "$run")/NEW.txt" ]; then pass; else fail "$label"; fi
rm -f "$STUB_WTS/agents/nocwd-agent.json"

# Row 5: files the kit writes in the run folder are new files renamed into place, never written through
# what is at that path (a link, a hard link) after the agent ran.
for plant in symlink hard; do
 STUB_PLANT=$plant invoke "$T/repo" "plant-$plant"
 label="$plant at wait.json, log.txt, result.md: the other files keep their content"
 ok=yes
 for f in wait.json log.txt result.md; do [ "$(cat "$STUB_WTS/victim-$f")" = "precious $f" ] || ok=no; done
 [ "$ok" = yes ] && pass || fail "$label"
 label="$plant: the run folder has its own regular files with the content"
 if [ "$code" -eq 0 ] && [ -f "$run/wait.json" ] && [ ! -L "$run/wait.json" ] && [ "$(nlinks "$run/wait.json")" = 1 ] &&
  jq -e '.status == "idle"' "$run/wait.json" >/dev/null && [ "$(cat "$run/result.md")" = 'stub final message' ] && [ ! -L "$run/result.md" ] &&
  [ "$(nlinks "$run/result.md")" = 1 ] && grep -q 'stub final message' "$run/log.txt" && [ ! -L "$run/log.txt" ] && [ "$(nlinks "$run/log.txt")" = 1 ]; then pass; else fail "$label"; fi
 label="$plant: no temp file is left in the run folder"
 check test -z "$(ls -A "$run" | grep -E '^(wait\.json|log\.txt|result\.md|continue-message\.txt)\.')"
done
label='a published file has the mode a plain redirect gave it'
check test "$(file_mode "$run/result.md")" = "$(printf '%o' $((0666 & ~$(umask))))"
printf 'Create NEW.txt. End with "items done: N of M".\n' > "$T/count-brief.md"
STUB_PLANT=symlink STUB_SEND_OK=yes TEST_BRIEF="$T/count-brief.md" invoke "$T/repo" plant-continue
label='continue-message.txt behind a link: the other file keeps its content, a regular file is sent'
if [ "$(cat "$STUB_WTS/victim-continue-message.txt")" = 'precious continue-message.txt' ] && [ -f "$run/continue-message.txt" ] && [ ! -L "$run/continue-message.txt" ] &&
 grep -q 'Nobody will answer you' "$run/continue-message.txt" && grep -q '^send ' "$STUB_ARGS"; then pass; else fail "$label"; fi
label='result.md after continues: our file with the stop note appended, the victim untouched'
if [ "$(cat "$STUB_WTS/victim-result.md")" = 'precious result.md' ] && [ ! -L "$run/result.md" ] && grep -q 'stopped early after 3 continues' "$run/result.md"; then pass; else fail "$label"; fi
# The appended notes go through the same path: a link at result.md is replaced, its target never written.
append_dir=$(TMPDIR="$HOME" mktmp)
printf 'precious\n' > "$T/victim-append"
ln -s "$T/victim-append" "$append_dir/result.md"
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; run_dir=$2; codex_paseo_append_result "(a note)"' _ "$BIN" "$append_dir"
label='a note appended to result.md behind a link: the target is not written, the note is in a regular file'
if [ "$(cat "$T/victim-append")" = precious ] && [ -f "$append_dir/result.md" ] && [ ! -L "$append_dir/result.md" ] && grep -qx '(a note)' "$append_dir/result.md"; then pass; else fail "$label"; fi
printf 'agent text\n' > "$append_dir/result.md"
ROUTING_KIT_HOME="$home" bash -c '. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; run_dir=$2; codex_paseo_append_result "(a note)"' _ "$BIN" "$append_dir"
label='a note appended to a plain result.md keeps its text'
check test "$(cat "$append_dir/result.md")" = 'agent text
(a note)'

# Row 10: a crash after the rename but before retained-at was written is resumed from the retained copy.
mv_cmd='. "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; run_cleanup "$2" "$3"'
nopatch_run crash-no-marker
age_run 25 26
reason='kit-codex-build (Paseo): no verified patch after 24 h; kept: no build.patch saved (nested repository)'
ROUTING_KIT_HOME="$home" bash -c "$mv_cmd" _ "$BIN" "$run" "$reason" >/dev/null 2>&1
rm -f "$run/retained-at"
jq --arg w "$reason" '.cleanup_step = "retaining" | .kept_why = $w' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
: > "$STUB_ARGS"
sweep_home
label='moved, retained-at never written: the next sweep finds the copy by its note and resumes (done, not gone)'
if [ ! -e "$run/wt" ] && jq -e --arg w "$reason" '.cleanup == "done" and .kept_why == $w and (has("cleanup_step") | not)' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
label='...and archives the agent and the workspace'
if grep -qx 'archive agent-from-paseo-762' "$STUB_ARGS" && grep -qx 'workspace archive workspace-762' "$STUB_ARGS" && jq -e '.archived == true and .workspace_archived == true' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
nopatch_run crash-lost
age_run 25 26
jq --arg w "$reason" '.cleanup_step = "retaining" | .kept_why = $w' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
rm -r "$run/wt"
# a note of another run, a note that is a link, and a copy with no note: none is this run's copy
mkdir -p "$home/retained/decoy"; printf 'retained_at=1\nfrom=%s/runs/other/wt\nwhy=x\n' "$home" > "$home/retained/decoy.why"
mkdir -p "$home/retained/linked"; printf 'retained_at=1\nfrom=%s/wt\nwhy=x\n' "$run" > "$T/linked-note"; ln -s "$T/linked-note" "$home/retained/linked.why"
mkdir -p "$home/retained/nonote"
: > "$STUB_ARGS"
sweep_home
label='intent recorded, tree gone, no retained copy anywhere: not gone, left pending with a reason'
if jq -e '.cleanup == "pending" and .cleanup_step == "retaining" and (.kept_why | length > 0)' "$run/manifest.json" >/dev/null && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS"; then pass; else fail "$label"; fi
label='the reason says the copy could not be found'
check jq -e '.kept_why | test("no retained copy")' "$run/manifest.json"
cp "$run/manifest.json" "$run/m.before"
sweep_home
label='a second sweep leaves that run exactly as it is'
check cmp -s "$run/m.before" "$run/manifest.json"
rm -r "$home/retained/decoy" "$home/retained/linked" "$home/retained/nonote" "$home/retained/decoy.why" "$home/retained/linked.why" 2>/dev/null

# Review 3: a retained-at only counts when the folder it names is there, directly in retained. Otherwise the
# search by note decides, and when that finds nothing either the run stays pending with its reason.
for case in missing outside nested link dotdot; do
  nopatch_run "stale-at-$case"
  age_run 25 26
  jq --arg w "$reason" '.cleanup_step = "retaining" | .kept_why = $w' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
  rm -r "$run/wt"; mkdir -p "$home/retained"
  case "$case" in
    missing) at="$home/retained/never-was" ;;
    outside) mkdir -p "$T/not-retained/copy"; at="$T/not-retained/copy" ;;
    nested) mkdir -p "$home/retained/a/b"; at="$home/retained/a/b" ;;
    link) mkdir -p "$T/not-retained/target"; ln -s "$T/not-retained/target" "$home/retained/linkcopy"; at="$home/retained/linkcopy" ;;
    dotdot) at="$home/retained/.." ;;
  esac
  printf '%s\n' "$at" > "$run/retained-at"
  : > "$STUB_ARGS"
  sweep_home
  label="retained-at names a folder that is $case: not a completed move, the run stays pending with its reason"
  if jq -e '.cleanup == "pending" and .cleanup_step == "retaining" and (.kept_why | test("no retained copy"))' "$run/manifest.json" >/dev/null && ! grep -Eq '^(archive|workspace archive) ' "$STUB_ARGS"; then pass; else fail "$label"; fi
  rm -r "$home/retained/a" "$home/retained/linkcopy" 2>/dev/null; rm -f "$home/retained/linkcopy"
done
# a stale retained-at does not hide the real copy: it is found by its note
nopatch_run stale-at-found
age_run 25 26
ROUTING_KIT_HOME="$home" bash -c "$mv_cmd" _ "$BIN" "$run" "$reason" >/dev/null 2>&1
printf '%s\n' "$home/retained/never-was" > "$run/retained-at"
jq --arg w "$reason" '.cleanup_step = "retaining" | .kept_why = $w' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
: > "$STUB_ARGS"
sweep_home
label='a retained-at that names nothing, and the copy there under its note: the sweep finds the copy and finishes (done)'
if [ ! -e "$run/wt" ] && jq -e '.cleanup == "done" and (has("cleanup_step") | not)' "$run/manifest.json" >/dev/null && grep -qx 'archive agent-from-paseo-762' "$STUB_ARGS"; then pass; else fail "$label"; fi

# Row 10, second half: a retained run whose workspace archive failed is tried again by a later sweep.
nopatch_run ws-retry
age_run 25 26
STUB_WS_ARCHIVE_FAIL=yes sweep_home
label='tree retained but the workspace archive failed: the run stays pending, not finished'
if [ ! -e "$run/wt" ] && [ -f "$home/retained/$(basename "$run")/NEW.txt" ] &&
 jq -e '.cleanup == "pending" and .workspace_archived == false and .cleanup_step == "retaining" and (.kept_why | length > 0)' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
: > "$STUB_ARGS"
sweep_home
label='the next sweep archives the workspace and finishes the run'
if grep -qx 'workspace archive workspace-762' "$STUB_ARGS" && jq -e '.cleanup == "done" and .workspace_archived == true and .archived == true and (has("cleanup_step") | not) and (.kept_why | length > 0)' "$run/manifest.json" >/dev/null &&
 [ -f "$home/retained/$(basename "$run")/NEW.txt" ]; then pass; else fail "$label"; fi
# On purpose: another agent may be in the workspace. The workspace is left open and that is final.
nopatch_run ws-shared
age_run 25 26
STUB_LS='[{"id":"other-one","status":"idle","cwd":"/elsewhere"}]' sweep_home
label='tree retained, another agent may be in the workspace: it stays open on purpose, the run is done'
if [ ! -e "$run/wt" ] && ! grep -q '^workspace archive' "$STUB_ARGS" && jq -e '.cleanup == "done" and .workspace_archived == false' "$run/manifest.json" >/dev/null; then pass; else fail "$label"; fi
STUB_LS='[{"id":"other-one","status":"idle","cwd":"/elsewhere"}]' sweep_home
label='...and a later sweep does not come back to it'
check test -z "$(grep -E '^(workspace archive|archive|stop) ' "$STUB_ARGS")"
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
printf 'test_codex_build_paseo: %s passed, %s failed (expanded cases)\n' "$PASS_COUNT" "$FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
