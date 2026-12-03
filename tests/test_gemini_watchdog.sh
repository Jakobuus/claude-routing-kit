#!/bin/bash
# Recreate the inherited EXIT trap in the watchdog shell before its Python exec.
. "$(dirname "$0")/lib.sh"
. "$RK_TEST_ROOT/tests/gemini-evidence.sh"
T=$(mktmp)
export ROUTING_KIT_HOME="$T/home"
mkdir -p "$T/repo"
git -C "$T/repo" init -q
git -C "$T/repo" -c user.name=Test -c user.email=you@example.com commit --allow-empty -qm init
echo build > "$T/brief"
# Load the real builder's initialization and exit handler, stopping before it starts a build.
# A separate fixture lets us reproduce the fork-before-exec signal window without sleeps.
/usr/bin/python3 - "$RK_TEST_ROOT/plugins/routing-kit/bin/kit-gemini-build" "$T/handler.sh" "$T/cancel.sh" "$T/exit-cancel.sh" <<'PY'
from pathlib import Path
import shlex
import sys
source = Path(sys.argv[1])
s = source.read_text()
marker = '\nif [ -z "$MODEL" ]; then'
assert marker in s, 'could not isolate the builder initialization and exit handler'
s = s.split(marker, 1)[0]
s = s.replace('BIN_DIR="$(cd "$(dirname "$0")" && pwd -P)"', 'BIN_DIR=' + shlex.quote(str(source.parent)))
Path(sys.argv[2]).write_text(s + '\n')
# Exercise the actual normal-completion cancellation commands too.
full = source.read_text()
start = full.index('agy_elapsed=$((SECONDS - agy_start))\n')
stop = full.index("watchdog=''", start)
Path(sys.argv[3]).write_text(full[start:].split('\n', 1)[1][:stop - start - len('agy_elapsed=$((SECONDS - agy_start))\n')])
exit_cancel = next(line for line in full.splitlines() if 'if [ -n "$watchdog" ]; then' in line)
Path(sys.argv[4]).write_text(exit_cancel + '\n')
PY
cat >> "$T/handler.sh" <<'SH'
BASE=$(kit_git -C "$REPO" rev-parse HEAD)
run_dir=$(run_export "$REPO" "$NAME") || exit $?
wt="$run_dir/wt"
run_claim "$run_dir"
printf '%s\n' "$run_dir" > "$TEST_MARK/run"
run_agent_started "$run_dir" || exit 1
echo unique-work > "$wt/changed"
if [ "$NAME" = repointed ]; then
 rm -rf "$wt/.git"
 printf 'gitdir: /nonexistent\n' > "$wt/.git"
 mkfifo "$wt/pipe"
fi
# A signal can arrive after fork, before bash resets the inherited EXIT trap.
# Invoke that real handler with precisely the child's captured state.
if [ "$TEST_ACTION" = trap ]; then
 ( trap on_exit EXIT; exit 0 )
else
 (
  # Bash 3.2 can receive TERM before incrementing its subshell counter.
  BASH_SUBSHELL=0
  trap on_exit EXIT
  trap 'exit 0' TERM
  : > "$TEST_MARK/ready"
  while :; do :; done
 ) &
 watchdog=$!
 for ((attempt=0; attempt<1000; attempt++)); do
  [ ! -f "$TEST_MARK/ready" ] || break
  sleep .01
 done
 . "$TEST_CANCEL"
 watchdog=''
fi
# These observations precede the legitimate parent EXIT handler below.
[ ! -f "$wt/changed" ] || cp "$wt/changed" "$TEST_MARK/changed"
[ ! -e "$run_dir/manifest.json" ] || touch "$TEST_MARK/child-manifest"
[ ! -e "$run_dir/retained-at" ] || touch "$TEST_MARK/child-retained"
cleanup=kept
cleanup_reason='test keeps the parent copy'
SH
for action in trap cancel exit-cancel; do
for mode in plain repointed; do
 mark="$T/$action-$mode"
 mkdir "$mark"
 out=$(env TEST_ACTION="$action" TEST_CANCEL="$T/$action.sh" TEST_MARK="$mark" "$RK_TEST_ROOT/tests/with-timeout" 120 /bin/bash "$T/handler.sh" --repo "$T/repo" --name "$mode" --brief "$T/brief" --model stub 2>&1)
 assert_eq 0 "$?" "$action/$mode parent can finish after the watchdog shell exits"
 run=$(cat "$mark/run")
 assert_eq kept "$(jq -r .cleanup "$run/manifest.json" 2>/dev/null)" "$action/$mode parent writes its final manifest"
 assert_eq unique-work "$(cat "$mark/changed" 2>/dev/null)" "$action/$mode watchdog leaves work at the reported path"
 assert_eq no "$([ -e "$mark/child-manifest" ] && echo yes || echo no)" "$action/$mode watchdog does not write a manifest"
 assert_eq no "$([ -e "$mark/child-retained" ] && echo yes || echo no)" "$action/$mode watchdog does not move the copy"
done
done
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
