#!/bin/bash
# Independent part 2 of codex_build_paseo; every original case runs once.
. "$(dirname "$0")/cases/codex_build_paseo_setup.sh"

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
hh=$(cachetmp)
: > "$STUB_ARGS"
env ROUTING_KIT_HOME="$hh" "$BIN" --paseo --repo "$T/bigrepo" --name sigclone --brief "$T/brief.md" >/dev/null 2>&1 &
bpid=$!
( sleep 120; kill -KILL "$bpid" 2>/dev/null ) &
clone_timer=$!
seen=no
for ((w=0; w<2000; w++)); do
  if ls -d "$hh"/head-* >/dev/null 2>&1; then seen=yes; kill -TERM "$bpid" 2>/dev/null; break; fi
  sleep 0.005
done
wait "$bpid" 2>/dev/null
kill "$clone_timer" 2>/dev/null; wait "$clone_timer" 2>/dev/null
label='the head copy was seen while it was being made (the signal hit the clone)'
check test "$seen" = yes
label='a signal during the clone leaves no head copy behind'
check test -z "$(ls -d "$hh"/head-* 2>/dev/null)"
mkdir -p "$hh/head-OLD123" "$hh/head-NEW456"
touch -t 202001010000 "$hh/head-OLD123"
run_with_timeout 120 env ROUTING_KIT_HOME="$hh" "$BIN" --paseo --repo "$T/repo" --name headsweep --brief "$T/brief.md" >/dev/null 2>&1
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

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
