#!/bin/bash
# Paseo behavior and scrubbed-export isolation regressions.
. "$(dirname "$0")/lib.sh"
BIN="$(cd "$(dirname "$0")/.." && pwd -P)/plugins/routing-kit/bin/kit-codex-build"
# Successful repos must be outside the forbidden system temp roots.
T=$(cachetmp) || exit 1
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
 if [ "${TEST_HOME_TMP:-}" = yes ]; then home=$(mktmp); else home=$(cachetmp); fi
 [ "${TEST_PROFILE:-}" != broken ] || echo broken > "$home/profile.json"
 [ "${TEST_PROFILE:-}" != yes ] || echo '{"codex_build_transport":"paseo"}' > "$home/profile.json"
 [ "${TEST_PROFILE:-}" != pill ] || echo '{"paseo":true}' > "$home/profile.json"
 [ "${TEST_PROFILE:-}" != pill-direct ] || echo '{"paseo":true,"codex_build_transport":"direct"}' > "$home/profile.json"
 [ "${TEST_PROFILE:-}" != pill-transport ] || echo '{"paseo":false,"codex_build_transport":"paseo"}' > "$home/profile.json"
 out=$(run_with_timeout 120 env ROUTING_KIT_HOME="$home" ${TEST_ENV:-} "$BIN" ${TEST_TRANSPORT:---paseo} --repo "$1" --name "$2" --brief "${TEST_BRIEF:-$T/brief.md}" ${TEST_OPTIONS:-} 2>&1)
 code=$?
 run=$(find "$home/runs" -name manifest.json -print 2>/dev/null | head -1)
 run=${run%/manifest.json}
}
check() { if "$@"; then pass; else fail "$label"; fi; }

# Helpers used by independently run parts. No cases run when this is sourced.
sweep_home() {
 : > "$STUB_ARGS"
 sweep_out=$(ROUTING_KIT_HOME="$home" bash -c 'set -uo pipefail; . "$(dirname "$1")/kit-common"; . "$(dirname "$1")/../lib/export.sh"; . "$(dirname "$1")/../lib/codex-paseo-build.sh"; codex_paseo_sweep' _ "$BIN" 2>&1)
}

mkrun() { # NAME CLEANUP [REPO]
 mkdir -p "$home/runs/m1-$1"
 jq -n --arg a "$1" --arg c "$2" --arg repo "${3:-$T/repo}" --arg base "$base" --arg wt "$home/runs/m1-$1/wt" \
  '{agent:$a,repo:$repo,base:$base,worktree:$wt,started:"2020-01-01T00:00:00Z",cleanup:$c,archived:false}' > "$home/runs/m1-$1/manifest.json"
}

mkagent() { # ID CWD STATUS PERMISSIONS-JSON [REPORTED-ID]
 jq -n --arg id "${5:-$1}" --arg cwd "$2" --arg st "$3" --argjson perms "$4" \
  '{Id:$id,Cwd:$cwd,Status:$st,Archived:false,PendingPermissions:$perms}' > "$STUB_WTS/agents/$1.json"
}

mkother() { # ID CWD CREATED
 jq -n --arg id "$1" --arg cwd "$2" --arg at "$3" '{Id:$id,Cwd:$cwd,Status:"running",Archived:false,CreatedAt:$at,PendingPermissions:[]}' > "$STUB_WTS/agents/$1.json"
}

hours_ago() { date -u -v-"$1"H +%FT%TZ 2>/dev/null || date -u -d "$1 hours ago" +%FT%TZ; }

age_run() { # HOURS-SINCE-ENDED HOURS-SINCE-STARTED
 jq --arg e "$(hours_ago "$1")" --arg s "$(hours_ago "$2")" '.ended=$e | .started=$s' "$run/manifest.json" > "$run/m.t" && mv "$run/m.t" "$run/manifest.json"
}

nopatch_run() { # NAME: a finished build whose tree cannot be staged (nested repo): pending, tree kept
 export STUB_NESTED_GIT=yes
 invoke "$T/repo" "$1"
 unset STUB_NESTED_GIT
}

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


base=$(git -C "$T/repo" rev-parse HEAD)
