#!/bin/bash
# Independent part 7 of codex_build_paseo; every original case runs once.
. "$(dirname "$0")/cases/codex_build_paseo_setup.sh"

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
append_dir=$(cachetmp)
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
[ "$FAIL_COUNT" -eq 0 ]
