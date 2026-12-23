#!/bin/bash
# tests/test_cleanup_checks.sh -- the copy an agent worked in is DELETED when its work is proven to be
# saved and MOVED to <kit home>/retained (with a reason) otherwise. lib/export.sh run_cleanup_checked,
# which hands the copy to settle (lib/settle.py; the command itself is tested in test_settle.sh):
#   (a) build.patch saved and applies to the base commit, or a checked "no changes"
#   (b) staging the copy again gives the same patch; its .git holds no commit outside HEAD's history
#   (c) no agent still open in it, no process in it
# Files the patch cannot hold (an ignored log) are saved into the run's leftovers folder first.
# Cases run the shared function directly, then through each builder with stubs: direct Codex,
# Gemini, locked-build (macOS) and kit-selftest. Every kit home is a temp dir.
. "$(dirname "$0")/lib.sh"
. "$RK_TEST_ROOT/tests/agy-auth.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
BIN="$ROOT/plugins/routing-kit/bin"
LSOF_REAL=$(command -v lsof 2>/dev/null)
export ROUTING_KIT_HOME=$(mktmp)/lib-home
. "$BIN/kit-common"
. "$ROOT/plugins/routing-kit/lib/export.sh"

mk_src_repo() {
  local d
  d=$(mktmp)
  git -C "$d" init -q
  git -C "$d" config user.email you@example.com
  git -C "$d" config user.name "Test User"
  echo hello > "$d/a.txt"
  echo '*.log' > "$d/.gitignore"
  git -C "$d" add a.txt .gitignore
  git -C "$d" commit -q -m init
  echo "$d"
}

# A repo that ignores the usual regenerable leftovers (and tracks a file inside a folder named .cache).
mk_regen_repo() {
  local d
  d=$(mk_src_repo)
  printf '%s\n' '*.log' '__pycache__/' '.pytest_cache/' 'node_modules/' '.DS_Store' '.coverage' '.cache/*.bin' > "$d/.gitignore"
  mkdir -p "$d/.cache"; echo tracked > "$d/.cache/tracked.txt"
  git -C "$d" add .gitignore .cache/tracked.txt
  git -C "$d" commit -q -m regen
  echo "$d"
}

# --- the shared function, case by case ---------------------------------------
# libcase NAME -- runs in a subshell with its own kit home; prints
#   result=<deleted|kept> wt=<yes|no> retained=<yes|no> why=<the note's why line>
libcase() {
  (
    local name="$1" repo home run base
    case "$name" in regen*|cache-tracked) repo=$(mk_regen_repo) ;; *) repo=$(mk_src_repo) ;; esac
    home=$(mktmp)
    export ROUTING_KIT_HOME="$home"
    KIT_HOME="$home"
    base=$(git -C "$repo" rev-parse HEAD)
    run=$(run_export "$repo" "$name") || { echo "export failed"; exit 1; }
    case "$name" in nostart*) ;; *) false ;; esac && {
      # no agent is started in these: only what a person (or nobody) did to the copy before one would have been
      case "$name" in
        nostart-edited) echo "a person's edit" >> "$run/wt/a.txt" ;;
        nostart-added) echo "a person's file" > "$run/wt/mine.txt" ;;
        nostart-ignored) echo "a person's notes" > "$run/wt/notes.log" ;;
        nostart-patch) echo "a person's edit" >> "$run/wt/a.txt"; echo "not a patch of this copy" > "$run/build.patch" ;;
      esac
      if [ "$name" = nostart-norepo ]; then run_cleanup_own "$run" "case ended"; else run_cleanup_own "$run" "case ended" "$repo" "$base"; fi
      echo "patch=$([ -e "$run/build.patch" ] && echo yes || echo no) edit=$(tail -1 "$home/retained/$(basename "$run")/a.txt" 2>/dev/null)"
    }
    case "$name" in nostart*) ;; *)
      run_agent_started "$run"
      case "$name" in
        clean|open)
          echo new > "$run/wt/new.txt"; echo changed >> "$run/wt/a.txt"
          run_build_patch "$run/wt" ;;
        open-left)
          echo new > "$run/wt/new.txt"; echo secret > "$run/wt/debug.log"
          run_build_patch "$run/wt" ;;
        open-nopatch)
          echo new > "$run/wt/new.txt" ;;
        regen|regen-log|regen-open|regen-log-nosave)
          echo new > "$run/wt/new.txt"
          mkdir -p "$run/wt/__pycache__" "$run/wt/.pytest_cache/v" "$run/wt/node_modules/p" "$run/wt/deep/__pycache__" "$run/wt/x.egg-info"
          echo b > "$run/wt/__pycache__/x.pyc"; echo c > "$run/wt/.pytest_cache/v/c"; echo j > "$run/wt/node_modules/p/i.js"
          echo b > "$run/wt/deep/__pycache__/y.cpython-312.pyc"; echo i > "$run/wt/x.egg-info/PKG-INFO"
          echo d > "$run/wt/.DS_Store"; echo cov > "$run/wt/.coverage"; echo o > "$run/wt/loose.pyo"
          case "$name" in regen-log*) echo notes > "$run/wt/notes.log" ;; esac
          [ "$name" = regen-log-nosave ] && ln -s "$home" "$run/leftovers"
          run_build_patch "$run/wt" ;;
        regen-hardlink)
          # the 28 Nov failure: npm install leaves hard-linked binaries; the build must still save its patch
          echo new > "$run/wt/new.txt"; mkdir -p "$run/wt/node_modules/esbuild/bin"
          echo host > "$home/host-file"; ln "$home/host-file" "$run/wt/node_modules/esbuild/bin/esbuild"
          run_build_patch "$run/wt" || echo "PATCH-FAILED"
          grep -q '^+++ b/new.txt' "$run/build.patch" && echo "patch-has-work" > "$home/proof" ;;
        regen-newvenv)
          # a new folder named like a dependency folder holds generated content by definition: not in the patch, not kept
          echo new > "$run/wt/new.txt"; mkdir -p "$run/wt/venv"; echo 'print(1)' > "$run/wt/venv/x.py"
          run_build_patch "$run/wt" ;;
        cache-tracked)
          echo changed > "$run/wt/.cache/tracked.txt"; echo blob > "$run/wt/.cache/new.bin"
          run_build_patch "$run/wt" ;;
        nochange)
          run_build_patch "$run/wt" ;;
        nopatch)
          echo new > "$run/wt/new.txt" ;;
        badpatch)
          echo changed > "$run/wt/a.txt"
          run_build_patch "$run/wt"
          sed 's/^-hello$/-not hello/' "$run/build.patch" > "$run/build.patch.x" && mv "$run/build.patch.x" "$run/build.patch" ;;
        ignored|ignored-nosave)
          echo new > "$run/wt/new.txt"; echo secret > "$run/wt/debug.log"
          [ "$name" = ignored-nosave ] && ln -s "$home" "$run/leftovers"   # a link there: the save is refused
          run_build_patch "$run/wt" ;;
        untracked)
          echo new > "$run/wt/new.txt"
          run_build_patch "$run/wt"
          sleep 1.1
          echo late > "$run/wt/late.txt" ;;
        overwrite)
          run_build_patch "$run/wt"
          echo overwritten > "$run/wt/a.txt"; touch -t 202001010000 "$run/wt/a.txt" ;;
        removed)
          run_build_patch "$run/wt"
          rm "$run/wt/a.txt" ;;
        stash)
          echo stashed-work >> "$run/wt/a.txt"
          git -C "$run/wt" -c user.name=a -c user.email=a@b stash push -q
          run_build_patch "$run/wt" ;;
        branch)
          # work parked on another branch: a commit that HEAD's history does not hold
          git -C "$run/wt" checkout -q -b alt; echo parked > "$run/wt/parked.txt"; git -C "$run/wt" add parked.txt
          git -C "$run/wt" -c user.name=a -c user.email=a@b commit -q -m parked
          git -C "$run/wt" checkout -q -
          run_build_patch "$run/wt" ;;
        branch-empty)
          # a new branch name with no commit of its own holds no work
          echo new > "$run/wt/new.txt"; git -C "$run/wt" branch alt
          run_build_patch "$run/wt" ;;
        unreadable)
          run_build_patch "$run/wt"
          mkdir "$run/wt/hidden"; echo work > "$run/wt/hidden/work.log"; chmod 000 "$run/wt/hidden" ;;
        modified-late)
          echo new > "$run/wt/new.txt"
          run_build_patch "$run/wt"
          sleep 1.1
          echo late >> "$run/wt/a.txt" ;;
        existing-branch)
          # review 2, finding 9: work committed on the branch the export made, then the working tree put
          # back to the base. No new ref name, an empty patch, and the commit is the only place the work is.
          echo work > "$run/wt/w.txt"; git -C "$run/wt" add w.txt
          git -C "$run/wt" -c user.name=a -c user.email=a@b commit -q -m work
          git -C "$run/wt" checkout -q --detach "$base"
          run_build_patch "$run/wt" ;;
        own-branch)
          # a commit on the branch the agent worked on is fine: its content is in the working tree
          echo work > "$run/wt/w.txt"; git -C "$run/wt" add w.txt
          git -C "$run/wt" -c user.name=a -c user.email=a@b commit -q -m work
          run_build_patch "$run/wt" ;;
        busy|busy-nopatch)
          # no agent is reported, but a process the builder did not know of sits in the copy: settle finds it
          echo new > "$run/wt/new.txt"
          [ "$name" = busy-nopatch ] || run_build_patch "$run/wt"
          ( cd "$run/wt" && exec sleep 30 ) >/dev/null 2>&1 &
          echo $! > "$home/busy.pid"
          while [ "$(ps -o comm= -p "$(cat "$home/busy.pid")" 2>/dev/null | sed 's|.*/||')" != sleep ]; do sleep 0.05; done ;;
        export-forged)
          # review 2, finding 9: the agent adds its ignored log to the run folder's export list
          echo new > "$run/wt/new.txt"; echo secret > "$run/wt/debug.log"
          printf './debug.log\0' >> "$run/export-files"
          run_build_patch "$run/wt" ;;
      esac
      if [ "$name" = open ] || [ "$name" = open-left ] || [ "$name" = open-nopatch ] || [ "$name" = regen-open ]; then
        run_cleanup_checked "$run" "case ended" "$repo" "$base" "agent abc is still running"
      else
        run_cleanup_checked "$run" "case ended" "$repo" "$base"
      fi ;;
    esac
    [ ! -s "$home/busy.pid" ] || kill "$(cat "$home/busy.pid")" 2>/dev/null
    printf 'result=%s wt=%s retained=%s keep=%s repo=%s base=%s checked_at=%s left=[%s] %s\n' "${RUN_CLEANUP_RESULT:-unset}" \
      "$([ -e "$run/wt" ] && echo yes || echo no)" \
      "$([ -d "$home/retained/$(basename "$run")" ] && echo yes || echo no)" \
      "$(sed -n 's/^keep=//p' "$home/retained/$(basename "$run").why" 2>/dev/null | head -1)" \
      "$(sed -n 's/^repo=//p' "$home/retained/$(basename "$run").why" 2>/dev/null | head -1)" \
      "$(sed -n 's/^base=//p' "$home/retained/$(basename "$run").why" 2>/dev/null | head -1)" \
      "$(sed -n 's/^checked_at=//p' "$home/retained/$(basename "$run").why" 2>/dev/null | head -1)" \
      "$(ls "$run/leftovers" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')" \
      "$(grep '^why=' "$home/retained/$(basename "$run").why" 2>/dev/null | head -1)"
  )
}

out=$(libcase clean)
assert_contains "$out" "result=deleted wt=no retained=no" "clean run: the copy is deleted"
out=$(libcase nochange)
assert_contains "$out" "result=deleted wt=no retained=no" "a checked 'no changes' run: the copy is deleted"
# review 3, finding 8: a copy no agent was started in is not deleted on that say-so. It is settled like any
# other, against an empty patch: deleted when it is still the base commit, kept when a person changed it
out=$(libcase nostart)
assert_contains "$out" "result=deleted wt=no retained=no" "a copy no agent started in, untouched: deleted"
assert_contains "$out" "patch=no" "... and the empty patch that was written to prove it is taken away again"
out=$(libcase nostart-edited)
assert_contains "$out" "result=kept wt=no retained=yes keep=unsaved" "a copy no agent started in, edited by a person: kept"
assert_contains "$out" "edit=a person's edit" "... with the edit in it"
assert_contains "$out" "why=case ended; no agent was started in it; kept: the copy no longer matches build.patch" "... and the note says why"
assert_contains "$out" "patch=no" "... no empty patch is left to say 'no changes' about it"
out=$(libcase nostart-added)
assert_contains "$out" "result=kept wt=no retained=yes keep=unsaved" "a copy no agent started in, with a new file in it: kept"
out=$(libcase nostart-ignored)
assert_contains "$out" "result=deleted wt=no retained=no" "a copy no agent started in, with a file git ignores in it: deleted"
assert_contains "$out" "left=[notes.log]" "... after that file was saved into the record"
out=$(libcase nostart-patch)
assert_contains "$out" "result=kept wt=no retained=yes keep=unsaved" "a copy no agent started in, with a build.patch already there: judged against that patch, kept"
assert_contains "$out" "patch=yes" "... and a patch this did not write is left alone"
out=$(libcase nostart-norepo)
assert_contains "$out" "result=kept wt=no retained=yes" "a copy no agent started in, and no repo to prove it against: kept (moved), not deleted"

out=$(libcase nopatch)
assert_contains "$out" "result=kept wt=no retained=yes" "(a) no build.patch: the copy is retained"
assert_contains "$out" "no build.patch saved" "(a) no build.patch: the note says why"
out=$(libcase badpatch)
assert_contains "$out" "result=kept wt=no retained=yes" "(a) a patch that does not apply to the base: retained"
assert_contains "$out" "does not apply to the base commit" "(a) bad patch: the note says why"
out=$(libcase ignored)
assert_contains "$out" "result=deleted wt=no retained=no" "(b) an ignored file the patch does not hold: saved as a leftover, the copy deleted"
assert_contains "$out" "left=[debug.log]" "(b) ignored file: it is in the record's leftovers folder"
out=$(libcase ignored-nosave)
assert_contains "$out" "result=kept wt=no retained=yes keep=unsaved" "(b) a leftover that cannot be saved: the copy is kept, for a look"
assert_contains "$out" "its leftover files could not be saved" "(b) failing save: the note says so"
assert_contains "$out" "leftovers is not a folder" "(b) failing save: ... and why"
out=$(libcase untracked)
assert_contains "$out" "result=kept wt=no retained=yes" "(b) an untracked file written after the patch: retained"
assert_contains "$out" "no longer matches build.patch" "(b) late file: the note says the copy changed after the patch"
out=$(libcase modified-late)
assert_contains "$out" "result=kept wt=no retained=yes" "(b) a tracked file changed after the patch: retained"
assert_contains "$out" "no longer matches build.patch" "(b) late change: the note says the copy changed after the patch"
# Astra review of 0a83f4e: content, not names or times.
out=$(libcase overwrite)
assert_contains "$out" "result=kept wt=no retained=yes" "a tracked file overwritten after the patch (old mtime kept): retained"
assert_contains "$out" "no longer matches build.patch" "overwritten file: the note says so"
out=$(libcase removed)
assert_contains "$out" "result=kept wt=no retained=yes" "a tracked file deleted after the patch: retained"
out=$(libcase stash)
assert_contains "$out" "result=kept wt=no retained=yes" "work in a git stash of the copy: retained"
assert_contains "$out" "refs/stash" "stash: the note names the ref"
out=$(libcase branch)
assert_contains "$out" "result=kept wt=no retained=yes" "a commit on another branch of the copy's .git: retained"
assert_contains "$out" "outside the history of HEAD" "other branch: the note says where the work is"
out=$(libcase branch-empty)
assert_contains "$out" "result=deleted wt=no retained=no" "a new branch name with no commit of its own: the copy is deleted"
out=$(libcase unreadable)
assert_contains "$out" "result=kept wt=no retained=yes" "a directory that cannot be read: retained, not deleted"
out=$(libcase existing-branch)
assert_contains "$out" "result=kept wt=no retained=yes keep=unsaved" "a commit on the export's own branch with the working tree back at the base: retained, unsaved"
assert_contains "$out" "the copy's .git holds" "existing branch: the note says the copy's .git holds work"
out=$(libcase own-branch)
assert_contains "$out" "result=deleted wt=no retained=no" "a commit on the current branch whose content is in the working tree: the copy is deleted"
out=$(libcase export-forged)
assert_contains "$out" "result=deleted wt=no retained=no" "an ignored log named in the run folder's export list: the copy is still deleted"
assert_contains "$out" "left=[debug.log]" "... and the log is saved as a leftover: the export list in the run folder hides nothing"
out=$(libcase open)
assert_contains "$out" "result=kept wt=no retained=yes" "(c) an agent still open: retained"
assert_contains "$out" "agent abc is still running" "(c) open agent: the note says why"

# --- regenerable leftovers never keep a copy; the classes are written into the note
out=$(libcase regen)
assert_contains "$out" "result=deleted wt=no retained=no" "only __pycache__, .pytest_cache, node_modules and the like left behind: the copy is deleted"
out=$(libcase regen-hardlink)
assert_contains "$out" "result=deleted wt=no retained=no" "hard-linked files in an unexported node_modules: the patch is saved and the copy is deleted"
case "$out" in *PATCH-FAILED*) fail "the patch could not be saved around hard-linked dependency files" ;; *) pass ;; esac
out=$(libcase regen-newvenv)
assert_contains "$out" "result=deleted wt=no retained=no" "a new venv/ is regenerable by name: it does not keep the copy"
out=$(libcase regen-log)
assert_contains "$out" "result=deleted wt=no retained=no" "a build that also leaves notes.log: the copy is deleted at once"
assert_contains "$out" "left=[notes.log]" "notes.log is saved in the record, the caches are not"
out=$(libcase regen-log-nosave)
assert_contains "$out" "result=kept wt=no retained=yes keep=unsaved" "notes.log that cannot be saved: the copy is kept"
assert_contains "$out" "its leftover files could not be saved" "... and the note says why"
out=$(libcase cache-tracked)
assert_contains "$out" "result=deleted wt=no retained=no" "a tracked file in a folder named .cache goes into the patch; a new ignored file beside it does not keep the copy"
src_c=$(mk_regen_repo); home_c=$(mktmp)
(
  export ROUTING_KIT_HOME="$home_c"; KIT_HOME="$home_c"
  run=$(run_export "$src_c" cachepatch); run_agent_started "$run"
  echo changed > "$run/wt/.cache/tracked.txt"; run_build_patch "$run/wt"
  grep -q '^+changed' "$run/build.patch" && echo patch-has-it > "$home_c/proof"
)
assert_eq patch-has-it "$(cat "$home_c/proof" 2>/dev/null)" "the change to the tracked file inside .cache is in build.patch"
# many files: all saved, and the builder is told how many
home_m=$(mktmp)
out=$(
  export ROUTING_KIT_HOME="$home_m"; KIT_HOME="$home_m"
  repo=$(mk_src_repo); base=$(git -C "$repo" rev-parse HEAD)
  run=$(run_export "$repo" many); run_agent_started "$run"
  for i in 1 2 3 4 5 6 7; do echo x > "$run/wt/f$i.log"; done
  run_build_patch "$run/wt"; run_cleanup_checked "$run" "case ended" "$repo" "$base"
  echo "result=$RUN_CLEANUP_RESULT saved=$RUN_CLEANUP_SAVED skipped=$RUN_CLEANUP_SKIPPED files=$(ls "$run/leftovers" | wc -l | tr -d ' ') note=[$(run_leftovers_note "$run")]"
)
assert_contains "$out" "result=deleted saved=7 skipped=0 files=7" "seven stray files: all saved, and counted for the builder"
assert_contains "$out" "note=[copy deleted; 7 leftover files saved in " "seven stray files: the builder's line says so"
# review 3, finding 1: commits the agent made in the copy are saved as a bundle before the copy goes, and
# the builder is told; a second copy of the same run gets a place of its own in the record (finding 6)
home_b=$(mktmp)
out=$(
  export ROUTING_KIT_HOME="$home_b"; KIT_HOME="$home_b"
  repo=$(mk_src_repo); base=$(git -C "$repo" rev-parse HEAD)
  run=$(run_export "$repo" commits); run_agent_started "$run"
  echo draft > "$run/wt/draft.md"; git -C "$run/wt" add draft.md; git -C "$run/wt" -c user.name=a -c user.email=a@b commit -q -m draft
  git -C "$run/wt" rm -q draft.md; git -C "$run/wt" -c user.name=a -c user.email=a@b commit -q -m "draft removed"
  echo x > "$run/wt/one.log"
  run_build_patch "$run/wt"; run_cleanup_checked "$run" "case ended" "$repo" "$base"
  echo "result=$RUN_CLEANUP_RESULT saved=$RUN_CLEANUP_SAVED skipped=$RUN_CLEANUP_SKIPPED commits=$RUN_CLEANUP_COMMITS place=$RUN_CLEANUP_PLACE note=[$(run_leftovers_note "$run")]"
  git -C "$repo" bundle verify "$run/leftovers-commits.bundle" >/dev/null 2>&1 && echo "bundle=verified"
  # the run folder gets a second copy (a builder that exported into it again); its leftovers do not replace the first's
  cp -R "$repo" "$run/wt"; rm -f "$run/wt/one.log"; echo y > "$run/wt/two.log"; : > "$run/build.patch"
  run_cleanup_checked "$run" "case ended again" "$repo" "$base"
  echo "second=$RUN_CLEANUP_RESULT saved=$RUN_CLEANUP_SAVED commits=$RUN_CLEANUP_COMMITS place=$RUN_CLEANUP_PLACE note=[$(run_leftovers_note "$run")] first=$(cat "$run/leftovers/one.log" 2>/dev/null) second=$(cat "$run/leftovers-2/two.log" 2>/dev/null)"
)
assert_contains "$out" "result=deleted saved=1 skipped=0 commits=2 place=leftovers note=[copy deleted; 1 leftover files saved in " "commits made in the copy: deleted, and counted for the builder"
assert_contains "$out" "/leftovers; its 2 commits saved in " "... the builder's line names the bundle"
assert_contains "$out" "/leftovers-commits.bundle]" "... by its path"
assert_contains "$out" "bundle=verified" "... and the bundle is one the source repo can read"
assert_contains "$out" "second=deleted saved=1 commits=0 place=leftovers-2 note=[copy deleted; 1 leftover files saved in " "a second copy in the same run folder: deleted, its leftovers in a place of their own"
assert_contains "$out" "/leftovers-2] first=x second=y" "... the builder's line names that place, and the first copy's file is still there"

out=$(libcase nopatch)
assert_contains "$out" "keep=unsaved" "class unsaved: no build.patch"
assert_contains "$out" "checked_at=" "the note records when it was checked"
assert_contains "$out" "base=" "the note records the base commit"
case "$out" in *"repo=/"*) pass ;; *) fail "the note records the repo ($out)" ;; esac
assert_eq "" "$(printf '%s' "$out" | grep -o 'checked_at= ')" "checked_at is not empty"
out=$(libcase overwrite)
assert_contains "$out" "keep=unsaved" "class unsaved: the copy changed after the patch"
out=$(libcase branch)
assert_contains "$out" "keep=unsaved" "class unsaved: a commit outside HEAD's history"
out=$(libcase open)
assert_contains "$out" "keep=agent-open" "class agent-open: clean patch, an agent may be open"
assert_contains "$out" "an agent may still be open in it, its work is in build.patch: agent abc is still running" "agent-open: the reason says the work is in the patch"
out=$(libcase open-left)
assert_contains "$out" "keep=agent-open" "agent open plus an ignored log: agent-open (the log is saved when the copy is settled later)"
assert_contains "$out" "left=[]" "agent open: nothing is saved out of a copy that may still be written"
out=$(libcase busy)
assert_contains "$out" "result=kept wt=no retained=yes keep=agent-open" "a process in the copy that only settle finds: kept as agent-open (its patch was checked)"
assert_contains "$out" "its work is in build.patch: a process still has its working directory or an open file in it: sleep pid" "... and the note names the process"
out=$(libcase busy-nopatch)
assert_contains "$out" "result=kept wt=no retained=yes keep=unsaved" "a process in a copy with no patch: unsaved, not agent-open"
assert_contains "$out" "no build.patch saved; an agent may also still be open in it: a process still has" "... both reasons, the patch first"
out=$(libcase open-nopatch)
assert_contains "$out" "keep=unsaved" "agent open and no patch: unsaved"
assert_contains "$out" "no build.patch saved; an agent may also still be open in it: agent abc is still running" "agent open and no patch: the patch problem comes first"
out=$(libcase regen-open)
assert_contains "$out" "keep=agent-open" "agent open with only regenerable leftovers: agent-open"

home_l=$(mktmp)
(
  export ROUTING_KIT_HOME="$home_l"; KIT_HOME="$home_l"
  repo=$(mk_src_repo); run=$(run_export "$repo" retain-link) || exit 1
  echo victim-content > "$home_l/victim"; ln -s "$home_l/victim" "$run/retained-at"
  dest=$(run_retain "$run" "test")
  echo "$dest" > "$home_l/dest"; echo "$run" > "$home_l/run"
)
run_l=$(cat "$home_l/run")
assert_eq victim-content "$(cat "$home_l/victim")" "run_retain: the file a link at retained-at points to is not written"
assert_eq no "$([ -L "$run_l/retained-at" ] && echo yes || echo no)" "run_retain: retained-at is a plain file, the link is replaced"
assert_eq "$(cat "$home_l/dest")" "$(cat "$run_l/retained-at")" "run_retain: retained-at names where the copy went"
assert_eq "" "$(ls -A "$run_l" | grep '^\.retained-at' )" "run_retain: no temporary file is left"

# --- review 2, finding 5: what is deleted is the copy that was checked, and nothing outside it is changed
# swapcase WHEN -- a clean build whose copy is swapped for another folder while the cleanup runs. WHEN:
# late (after the checks: the old code's `chmod -R` before its `rm -rf`, the new code's second look for
# busy processes, when the copy is already aside) or early (at the first look for busy processes). The
# stand-ins for chmod and lsof are on PATH; each swaps once and then runs the real command.
swapcase() {
  (
    local when="$1" repo home run base shim
    repo=$(mk_src_repo); home=$(mktmp); shim=$(mktmp)
    export ROUTING_KIT_HOME="$home"; KIT_HOME="$home"
    base=$(git -C "$repo" rev-parse HEAD)
    run=$(run_export "$repo" "swap-$when") || exit 1
    run_agent_started "$run"
    echo new > "$run/wt/new.txt"; run_build_patch "$run/wt"
    cat > "$shim/swap" <<SWAP
#!/bin/bash
[ ! -e "$home/swapped" ] || exit 0
: > "$home/swapped"
mv "$run/wt" "$home/moved-away" 2>/dev/null
mkdir "$run/wt" && echo precious > "$run/wt/keep.txt"
SWAP
    cat > "$shim/chmod" <<SHIM
#!/bin/bash
case "\$*" in *"$run/wt"*) [ "$when" != late ] || "$shim/swap" ;; esac
exec /bin/chmod "\$@"
SHIM
    cat > "$shim/lsof" <<SHIM
#!/bin/bash
case "$when:\$*" in late:*/.settling/*|early:*) "$shim/swap" ;; esac
exec "$LSOF_REAL" "\$@"
SHIM
    chmod +x "$shim/swap" "$shim/chmod" "$shim/lsof"
    PATH="$shim:$PATH" run_cleanup_checked "$run" "case ended" "$repo" "$base"
    printf 'swapped=%s precious=%s original=%s\n' "$([ -e "$home/swapped" ] && echo yes || echo no)" \
      "$(cat "$run/wt/keep.txt" "$home/retained/$(basename "$run")/keep.txt" 2>/dev/null | head -1)" \
      "$(cat "$home/moved-away/new.txt" 2>/dev/null)"
  )
}
if [ -n "$LSOF_REAL" ]; then
out=$(swapcase late)
assert_contains "$out" "swapped=yes" "swap after the checks: the swap happened"
assert_contains "$out" "precious=precious" "swap after the checks: the folder that took the copy's name is not deleted"
out=$(swapcase early)
assert_contains "$out" "swapped=yes" "swap before the copy is taken aside: the swap happened"
assert_contains "$out" "precious=precious" "swap before the copy is taken aside: the stand-in is never deleted"
assert_contains "$out" "original=new" "swap before the copy is taken aside: neither is the copy that was moved away"

# A node_modules file that is a hard link into a package store: deleting the copy must not change the
# mode of the file outside it (the old cleanup ran chmod -R u+rwx over every file).
home_h=$(mktmp)
out=$(
  export ROUTING_KIT_HOME="$home_h"; KIT_HOME="$home_h"
  repo=$(mk_regen_repo); base=$(git -C "$repo" rev-parse HEAD)
  run=$(run_export "$repo" hardlink-mode); run_agent_started "$run"
  echo new > "$run/wt/new.txt"; mkdir -p "$run/wt/node_modules/pkg/ro"
  echo store > "$home_h/store-file"; chmod 444 "$home_h/store-file"
  ln "$home_h/store-file" "$run/wt/node_modules/pkg/index.js"
  echo x > "$run/wt/node_modules/pkg/ro/f"; chmod 555 "$run/wt/node_modules/pkg/ro"; chmod 500 "$run/wt/node_modules/pkg"
  run_build_patch "$run/wt"; run_cleanup_checked "$run" "case ended" "$repo" "$base"
  printf 'result=%s wt=%s mode=%s content=%s\n' "$RUN_CLEANUP_RESULT" "$([ -e "$run/wt" ] && echo yes || echo no)" \
    "$(test_mode "$home_h/store-file")" "$(cat "$home_h/store-file")"
)
assert_contains "$out" "result=deleted wt=no" "a hard-linked file under node_modules: the copy is deleted, read-only folders included"
assert_contains "$out" "mode=444 content=store" "... and the file outside the copy keeps its mode and its content"

else
  echo "SKIP: no lsof on PATH; real process-check cleanup tests did not run" >&2
fi

# A copy that settle proved and could not finish deleting (a file that may not be removed): it is not put
# back and not retained; the builder is told where it is. What is left is listed as partial, and nothing
# finishes that deletion by itself (review 3, finding 4).
if command -v chflags >/dev/null 2>&1; then
  home_s=$(mktmp)
  out=$(
    export ROUTING_KIT_HOME="$home_s"; KIT_HOME="$home_s"
    repo=$(mk_regen_repo); base=$(git -C "$repo" rev-parse HEAD)
    run=$(run_export "$repo" stuck); run_agent_started "$run"
    echo new > "$run/wt/new.txt"; mkdir -p "$run/wt/node_modules"; echo x > "$run/wt/node_modules/held"; chflags uchg "$run/wt/node_modules/held"
    run_build_patch "$run/wt"; run_cleanup_checked "$run" "case ended" "$repo" "$base" 2>"$home_s/err"
    printf 'result=%s wt=%s retained=[%s] quarantined=%s\n' "$RUN_CLEANUP_RESULT" "$([ -e "$run/wt" ] && echo yes || echo no)" \
      "$(ls -A "$home_s/retained" 2>/dev/null)" "$(ls "$run/.settling" | grep -cv '\.')"
    chflags nouchg "$run"/.settling/wt.*/node_modules/held
    echo "listed=[$("$BIN/kit-settle" --recover "$run" | cut -f1)] left=[$(cat "$run"/.settling/wt.*/node_modules/held 2>/dev/null)]"
  )
  assert_contains "$out" "result=kept wt=no retained=[]" "a proven copy that could not be deleted: not put back, not retained, and not reported as deleted"
  assert_contains "$(cat "$home_s/err")" "is not where it was: its work is saved, but deleting it did not finish" "... the builder is told, with the folder that holds the rest"
  assert_contains "$out" "listed=[partial] left=[x]" "... kit-settle --recover lists what is left as partial and deletes none of it"
fi

# --- direct Codex ------------------------------------------------------------
mk_codex() { # NAME BODY -- a stub codex that runs BODY in the copy ($dir)
  local b
  b=$(mktmp)
  cat > "$b/codex" <<EOF
#!/bin/bash
cat >/dev/null
dir=""; prev=""
for a in "\$@"; do [ "\$prev" = "-C" ] && dir="\$a"; prev="\$a"; done
cd "\$dir" || exit 1
$2
exit 0
EOF
  chmod +x "$b/codex"
  echo "$b"
}
src=$(mk_src_repo)
brief=$(mktmp)/brief.md; echo 'do it' > "$brief"

home=$(mktmp)
bin=$(mk_codex clean 'echo hi > hello.txt')
out=$(env PATH="$bin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN/kit-codex-build" --no-paseo --repo "$src" --name direct-clean --brief "$brief" 2>&1)
assert_eq 0 "$?" "direct Codex, clean run: exit 0"
run=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
assert_eq "no" "$([ -e "$run/wt" ] && echo yes || echo no)" "direct Codex, clean run: the copy is deleted"
assert_eq "" "$(ls -A "$home/retained" 2>/dev/null)" "direct Codex, clean run: nothing is retained"
assert_contains "$(cat "$run/build.patch")" "+hi" "direct Codex, clean run: build.patch holds the work"

home=$(mktmp)
bin=$(mk_codex ignored 'echo hi > hello.txt; echo notes > debug.log')
out=$(env PATH="$bin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN/kit-codex-build" --no-paseo --repo "$src" --name direct-ignored --brief "$brief" 2>&1)
assert_eq 0 "$?" "direct Codex, ignored file: exit 0"
run=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
assert_eq "no" "$([ -e "$run/wt" ] && echo yes || echo no)" "direct Codex, ignored file: the copy is deleted"
assert_eq "" "$(ls -A "$home/retained" 2>/dev/null)" "direct Codex, ignored file: nothing is retained"
assert_eq notes "$(cat "$run/leftovers/debug.log" 2>/dev/null)" "direct Codex, ignored file: it is saved in the run's leftovers"
assert_contains "$out" "copy deleted; 1 leftover files saved in $run/leftovers" "direct Codex, ignored file: the result says what was saved"

# --- Gemini ------------------------------------------------------------------
mk_agy() { # BODY
  local b
  b=$(mktmp)
  printf '#!/bin/bash\n%s\necho '"'"'{"response":"done"}'"'"'\n' "$1" > "$b/agy"
  chmod +x "$b/agy"
  agy_test_status "$b/agy" build
  echo "$b/agy"
}
home=$(mktmp)
agy=$(mk_agy 'echo hi > hello.txt')
KIT_AGY_BIN="$agy" ROUTING_KIT_HOME="$home" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN/kit-gemini-build" --repo "$src" --name gem-clean --brief "$brief" --model stub >/dev/null 2>&1
assert_eq 0 "$?" "Gemini, clean run: exit 0"
run=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
assert_eq "no" "$([ -e "$run/wt" ] && echo yes || echo no)" "Gemini, clean run: the copy is deleted"
assert_eq "" "$(ls -A "$home/retained" 2>/dev/null)" "Gemini, clean run: nothing is retained"
assert_eq done "$(jq -r .cleanup "$run/manifest.json")" "Gemini, clean run: the manifest says done"

home=$(mktmp)
agy=$(mk_agy 'echo hi > hello.txt; echo notes > debug.log')
KIT_AGY_BIN="$agy" ROUTING_KIT_HOME="$home" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN/kit-gemini-build" --repo "$src" --name gem-ignored --brief "$brief" --model stub >/dev/null 2>&1
run=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
assert_eq "no" "$([ -e "$run/wt" ] && echo yes || echo no)" "Gemini, ignored file: the copy is deleted"
assert_eq "" "$(ls -A "$home/retained" 2>/dev/null)" "Gemini, ignored file: nothing is retained"
assert_eq notes "$(cat "$run/leftovers/debug.log" 2>/dev/null)" "Gemini, ignored file: it is saved in the run's leftovers"
assert_contains "$(cat "$run/result.md")" "copy deleted; 1 leftover files saved in $run/leftovers" "Gemini, ignored file: result.md says what was saved"
assert_eq done "$(jq -r .cleanup "$run/manifest.json")" "Gemini, ignored file: the manifest says done"

# A copy that has to be kept but cannot be moved (the retained folder is a plain file): the manifest
# never says "done" while the copy is still in the run folder.
home=$(mktmp)
mkdir -p "$home"; : > "$home/retained"
agy=$(mk_agy 'echo hi > hello.txt; echo w > w.txt; git add w.txt; git -c user.name=a -c user.email=a@b stash -q')   # a stash: the copy cannot just be deleted
KIT_AGY_BIN="$agy" ROUTING_KIT_HOME="$home" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN/kit-gemini-build" --repo "$src" --name gem-stuck --brief "$brief" --model stub >/dev/null 2>&1
run=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
assert_eq "yes" "$([ -e "$run/wt" ] && echo yes || echo no)" "Gemini, unmovable copy: it stays in the run folder"
assert_eq kept "$(jq -r .cleanup "$run/manifest.json")" "Gemini, unmovable copy: the manifest says kept, not done"

# A child that left the agent's process group (own session) and still has its folder as cwd: the
# copy is kept, not deleted under it.
pidf=$(mktmp)/child.pid
spawn='python3 -c "import subprocess,sys; p=subprocess.Popen([\"sleep\",\"15\"], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); open(sys.argv[1],\"w\").write(str(p.pid))" '"$pidf"
home=$(mktmp)
bin=$(mk_codex child "echo hi > hello.txt; $spawn")
env PATH="$bin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN/kit-codex-build" --no-paseo --repo "$src" --name direct-child --brief "$brief" >/dev/null 2>&1
run=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
assert_eq hi "$(cat "$home/retained/$(basename "$run")/hello.txt" 2>/dev/null)" "direct Codex, detached child still in the copy: the copy is retained"
assert_contains "$(cat "$home/retained/$(basename "$run").why" 2>/dev/null)" "a process still has" "direct Codex, detached child: the note says why"
kill "$(cat "$pidf")" 2>/dev/null
home=$(mktmp)
agy=$(mk_agy "echo hi > hello.txt; $spawn")
KIT_AGY_BIN="$agy" ROUTING_KIT_HOME="$home" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN/kit-gemini-build" --repo "$src" --name gem-child --brief "$brief" --model stub >/dev/null 2>&1
run=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
assert_eq hi "$(cat "$home/retained/$(basename "$run")/hello.txt" 2>/dev/null)" "Gemini, detached child still in the copy: the copy is retained"
kill "$(cat "$pidf")" 2>/dev/null

# --- locked-build (macOS: the Seatbelt jail) -----------------------------------
if [ "$(uname)" = Darwin ]; then
  TEST_KEY="test-key-$$-$(date +%s)-$RANDOM"
  mk_claude() { # BODY -- a native-shaped fake claude (readlink -f resolves under .local/share/claude/versions/)
    local root
    root=$(mktmp)
    mkdir -p "$root/.local/share/claude/versions/9.9.9" "$root/.local/bin"
    printf '#!/bin/bash\n%s\nprintf '"'"'{"usage":{"input_tokens":1,"output_tokens":1}}\\n'"'"'\n' "$1" > "$root/.local/share/claude/versions/9.9.9/claude"
    chmod +x "$root/.local/share/claude/versions/9.9.9/claude"
    ln -s "$root/.local/share/claude/versions/9.9.9/claude" "$root/.local/bin/claude"
    echo "$root/.local/bin/claude"
  }
  kc=$(mktmp)/security
  printf '#!/bin/bash\necho "%s"\n' "$TEST_KEY" > "$kc"; chmod +x "$kc"
  run_locked() { # HOME CLAUDE NAME
    mkdir -p "$1"
    printf '{"version":1,"claude_plan":"api","codex":"none","jules":false,"kimi":true,"glm":false,"paseo":false}\n' > "$1/profile.json"
    env ROUTING_KIT_HOME="$1" KIT_CLAUDE_BIN="$2" KIT_KEYCHAIN_CMD="$kc" PROVIDER_FOR_FAKE_KEYCHAIN=kimi \
      KIT_GATE_UPSTREAM="http://127.0.0.1:1" GATE_TEST_UPSTREAM_INSECURE=1 ROUTING_KIT_KEEP_RUNS=0 \
      "$RK_TEST_ROOT/tests/with-timeout" 120 bash "$BIN/locked-build" --provider kimi --repo "$src" --name "$3" --brief "$brief"
  }
  home=$(mktmp)
  claude=$(mk_claude 'echo hi > hello.txt')
  out=$(run_locked "$home" "$claude" locked-clean 2>&1)
  assert_locked_build_ok "$?" "$out" "locked-build, clean run"
  run=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
  assert_eq "no" "$([ -e "$run/wt" ] && echo yes || echo no)" "locked-build, clean run: the copy is deleted"
  assert_eq "" "$(ls -A "$home/retained" 2>/dev/null)" "locked-build, clean run: nothing is retained"
  assert_contains "$(cat "$run/build.patch")" "+hi" "locked-build, clean run: build.patch holds the work"

  home=$(mktmp)
  claude=$(mk_claude 'echo hi > hello.txt; echo notes > debug.log')
  out=$(run_locked "$home" "$claude" locked-ignored 2>&1)
  assert_locked_build_ok "$?" "$out" "locked-build, ignored file"
  run=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
  assert_eq "no" "$([ -e "$run/wt" ] && echo yes || echo no)" "locked-build, ignored file: the copy is deleted"
  assert_eq notes "$(cat "$run/leftovers/debug.log" 2>/dev/null)" "locked-build, ignored file: it is saved in the run's leftovers"
else
  echo "SKIP: locked-build cases need macOS (Seatbelt jail)" >&2
fi

# --- kit-selftest: its own copies are deleted ----------------------------------
home=$(mktmp)
printf '{"version":1,"claude_plan":"api","codex":"codex","jules":false,"kimi":false,"glm":false,"paseo":false}\n' > "$home/profile.json"
bin=$(mk_codex selftest 'echo hi > hello.txt')
# selftest asks `codex --version` first; the stub answers any call that has no -C
sed -i.bak 's|^cat >/dev/null$|[ "$1" = "--version" ] \&\& { echo "codex fake 0.0.0"; exit 0; }\ncat >/dev/null|' "$bin/codex"
out=$(env ROUTING_KIT_HOME="$home" PATH="$bin:$PATH" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN/kit-selftest" 2>&1)
assert_contains "$out" "codex: ok" "selftest: the codex check passes"
assert_eq "" "$(find "$home/runs" -mindepth 2 -maxdepth 2 -name wt 2>/dev/null)" "selftest: no copy is left in the run folder"
assert_eq "" "$(ls -A "$home/retained" 2>/dev/null)" "selftest: nothing is retained"
# A copy the builder had to keep (agent left an ignored file) is removed by selftest, by run name.
home=$(mktmp)
printf '{"version":1,"claude_plan":"api","codex":"codex","jules":false,"kimi":false,"glm":false,"paseo":false}\n' > "$home/profile.json"
bin=$(mk_codex selftest 'echo hi > hello.txt; echo notes > debug.log; echo "*.log" > .gitignore')
sed -i.bak 's|^cat >/dev/null$|[ "$1" = "--version" ] \&\& { echo "codex fake 0.0.0"; exit 0; }\ncat >/dev/null|' "$bin/codex"
# An unrelated retained copy whose name happens to match is never touched.
mkdir -p "$home/retained/2026-01-01-customer-kit-selftest-codex-ABC123"
echo valuable > "$home/retained/2026-01-01-customer-kit-selftest-codex-ABC123/valuable"
out=$(env ROUTING_KIT_HOME="$home" PATH="$bin:$PATH" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN/kit-selftest" 2>&1)
assert_contains "$out" "codex: ok" "selftest with a kept copy: the codex check passes"
assert_eq "2026-01-01-customer-kit-selftest-codex-ABC123" "$(ls -A "$home/retained" 2>/dev/null)" "selftest removes its own kept copy and nothing else"
assert_eq valuable "$(cat "$home/retained/2026-01-01-customer-kit-selftest-codex-ABC123/valuable" 2>/dev/null)" "selftest leaves an unrelated retained copy with a matching name alone"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
