#!/bin/bash
# kit-run-governor: quota spent vs work delivered.
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
GOV="$ROOT/plugins/routing-kit/bin/kit-run-governor"
T=$(mktmp)
export HOME="$T/home"; mkdir -p "$HOME"
export ROUTING_KIT_HOME="$T/kit"
Q="$T/quota.json"; P="$T/progress"; CALLS="$T/curl.calls"
export KIT_QUOTA_CMD="cat $Q"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> %s\n' "$CALLS" > "$T/curl"; chmod +x "$T/curl"
export KIT_RUN_GOVERNOR_CURL="$T/curl"
quota() { # codex_pct claude_pct [codex_stale]
  printf '{"codex":{"week":{"percent":%s,"stale":%s}},"claude":{"week":{"percent":%s,"stale":false}}}\n' "$1" "${3:-false}" "$2" > "$Q"
}
progress() { echo "$1" > "$P"; }
n=0
DEFAULT_BUDGETS='{"codex":40,"claude":5}'
setup() { # [budgets-json]
  n=$((n+1)); SD="$T/state$n"; C="$T/c$n.json"
  echo ticket > "$T/topic$n"
  cat > "$C" <<JSON
{"run":"r$n","state_dir":"$SD","progress_cmd":"cat $P","expected_deliverables":10,
 "budgets":${1:-$DEFAULT_BUDGETS},"stall_minutes":120,"pace_margin":0.25,"ntfy_topic_file":"$T/topic$n"}
JSON
  export KIT_RUN_GOVERNOR_NOW=1000000
}
run() { out=$("$GOV" "$@" 2>"$T/err"); rc=$?; }

# init baseline
setup; quota 10 20; progress 3
run init --contract "$C"
assert_eq 0 "$rc" "init exits 0"
assert_contains "$(cat "$SD/state.json")" '"delivered": 3' "baseline records delivered"
run init --contract "$C"
assert_eq 2 "$rc" "init refuses existing baseline"
run init --contract "$C" --force
assert_eq 0 "$rc" "init --force replaces"

# OK path
quota 12 20; progress 4
run check --contract "$C"
assert_eq 0 "$rc" "ok exits 0"
assert_eq "OK run=r$n delivered=1/10 spent=codex:2/40,claude:0/5" "$out" "ok line"
run status --contract "$C"
assert_contains "$out" "OK run=r$n" "status shows last line"
assert_contains "$out" "running" "status shows running"

# budget STOP (progress kept in step so only budget trips)
setup; quota 10 20; progress 0; run init --contract "$C"
quota 52 20; progress 10
run check --contract "$C"
assert_eq 3 "$rc" "budget stop exits 3"
assert_contains "$out" "STOP budget run=r$n" "budget reason"

# stall STOP
setup; quota 10 20; progress 0; run init --contract "$C"
quota 11 20; export KIT_RUN_GOVERNOR_NOW=$((1000000+7300))
run check --contract "$C"
assert_eq 3 "$rc" "stall stop exits 3"
assert_contains "$out" "STOP stall" "stall reason"
# no stall when no spend
setup; quota 10 20; progress 0; run init --contract "$C"
export KIT_RUN_GOVERNOR_NOW=$((1000000+7300))
run check --contract "$C"
assert_eq 0 "$rc" "idle without spend is not a stall"

# pace STOP: 15/40 = 0.375 spent, 0 delivered
setup; quota 10 20; progress 0; run init --contract "$C"
quota 25 20
run check --contract "$C"
assert_eq 3 "$rc" "pace stop exits 3"
assert_contains "$out" "STOP pace" "pace reason"
# below 0.3 spent does not trip pace
setup; quota 10 20; progress 0; run init --contract "$C"
quota 20 20
run check --contract "$C"
assert_eq 0 "$rc" "pace needs spent fraction >= 0.3"

# reset handling: 48 -> 50 (+2) -> 5 (reset, 0) -> 9 (+4) => spent 6
setup '{"codex":90,"claude":90}'; quota 48 0; progress 0; run init --contract "$C"
quota 50 0; progress 5; run check --contract "$C"
quota 5 0; progress 6; run check --contract "$C"
assert_eq 0 "$rc" "reset step ok"
quota 9 0; progress 7; run check --contract "$C"
assert_contains "$out" "codex:6/90" "spend counts only positive deltas across reset"

# stale / null ignored
setup '{"codex":90,"claude":90}'; quota 10 0; progress 0; run init --contract "$C"
quota 80 0 true; run check --contract "$C"
assert_contains "$out" "codex:0/90" "stale reading adds no spend"
printf '{"codex":{"week":{"percent":null}},"claude":null}\n' > "$Q"; run check --contract "$C"
assert_eq 0 "$rc" "null readings do not stop"
quota 14 0; run check --contract "$C"
assert_contains "$out" "codex:4/90" "spend resumes from last good reading"

# kit-quota failure and progress failure -> 4, no stop
setup; quota 10 20; progress 0; run init --contract "$C"
KIT_QUOTA_CMD=false run check --contract "$C"
assert_eq 4 "$rc" "quota failure exits 4"
assert_eq no "$([ -e "$SD/stopped" ] && echo yes || echo no)" "quota failure sets no stop"
echo notanumber > "$P"; run check --contract "$C"
assert_eq 4 "$rc" "bad progress exits 4"
progress 0

# marker persists until resume; ntfy exactly once
setup; quota 10 20; progress 0; run init --contract "$C"; rm -f "$CALLS"
quota 52 20; run check --contract "$C"
assert_eq 3 "$rc" "stop"
quota 10 20; run check --contract "$C"
assert_eq 3 "$rc" "stop marker persists"
assert_contains "$out" "STOP budget" "same stop line repeated"
run status --contract "$C"
assert_contains "$out" "STOPPED" "status shows stopped"
assert_eq 1 "$(wc -l < "$CALLS" | tr -d ' ')" "ntfy sent exactly once"
assert_contains "$(cat "$CALLS")" "https://ntfy.sh/ticket" "ntfy url"
assert_contains "$(cat "$CALLS")" "--max-time 20" "ntfy timeout"
case "$out$(cat "$T/err")" in *ticket*) fail "topic leaked to output" ;; *) pass ;; esac
run resume --contract "$C"
assert_eq 0 "$rc" "resume exits 0"
quota 10 20; run check --contract "$C"
assert_eq 3 "$rc" "still over budget after plain resume"
run resume --contract "$C" --new-budget-window
quota 11 20; run check --contract "$C"
assert_eq 0 "$rc" "new budget window re-baselines"
assert_contains "$out" "codex:1/40" "fresh spend after new window"

# bad contract / confinement
echo '{"run":"x"}' > "$T/bad.json"
run check --contract "$T/bad.json"
assert_eq 2 "$rc" "bad contract exits 2"
run check --contract "$T/missing.json"
assert_eq 2 "$rc" "missing contract exits 2"
setup; sed "s#\"state_dir\":\"[^\"]*\"#\"state_dir\":\"/etc/kit-gov\"#" "$C" > "$T/esc.json"
run init --contract "$T/esc.json"
assert_eq 2 "$rc" "state_dir outside home/tmp refused"
run bogus --contract "$C"
assert_eq 2 "$rc" "unknown subcommand exits 2"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" = 0 ]
