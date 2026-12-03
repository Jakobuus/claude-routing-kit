#!/bin/bash
# Independent part 6 of codex_build_paseo; every original case runs once.
. "$(dirname "$0")/cases/codex_build_paseo_setup.sh"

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

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
