#!/bin/bash
. "$(dirname "$0")/lib.sh"
. "$RK_TEST_ROOT/tests/agy-auth.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktmp)
export ROUTING_KIT_HOME="$T" QUOTA_NOW=2000000000
printf '%s\n' '{"claude_plan":"max","codex":"none","gemini":"none","jules":false}' > "$T/profile.json"
printf '%s\n' '{"resets":[{"type":"weekly","expires":2000100000},{"type":"fable","expires":2000200000},{"type":"weekly","expires":1999999999}]}' > "$T/claude-resets.json"
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 2 "$(printf '%s' "$out" | jq -r '.claude.resets.available')" 'default reset file'
assert_eq 1 "$(printf '%s' "$out" | jq -r '.claude.resets.fable')" 'reset types'
# The Claude reset list is hand-kept: the line says so, and how old it is once it is 7+ days old.
NOW=$QUOTA_NOW
ledger() {  # ledger <updated-json-fragment or empty> : writes the fixture with one expired entry
  printf '{%s"resets":[{"type":"weekly","expires":%s},{"type":"fable","expires":%s},{"type":"fable","expires":%s},{"type":"weekly","expires":%s}]}\n' \
    "$1" "$((NOW+864000))" "$((NOW+1000000))" "$((NOW+1200000))" "$((NOW-5))" > "$T/claude-resets.json"
}
dated() { python3 -c "import datetime,sys;print((datetime.datetime.fromtimestamp($NOW,datetime.timezone.utc)-datetime.timedelta(days=$1)).strftime('%Y-%m-%d'))"; }
claude_part() { TZ=UTC bash "$ROOT/plugins/routing-kit/bin/kit-quota" | sed 's/ │.*//'; }
for days in 0 6 7 15; do
  ledger "\"updated\":\"$(dated "$days")\","
  part=$(claude_part)
  assert_contains "$part" "3 resets banked (1 weekly, 2 Fable; next expires" "expired entry not counted, $days days"
  if [ "$days" -lt 7 ]; then
    assert_contains "$part" '; hand-kept list)' "no age under 7 days ($days)"
  else
    assert_contains "$part" "; hand-kept list, ${days}d old)" "age shown at $days days"
  fi
done
ledger ''
assert_contains "$(claude_part)" '; hand-kept list, age unknown)' 'no updated field'
ledger '"updated":"not-a-date",'
assert_contains "$(claude_part)" '; hand-kept list, age unknown)' 'malformed updated date'
ledger "\"updated\":\"$(dated 15)\","
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq ledger "$(printf '%s' "$out" | jq -r .claude.resets.source)" 'json source ledger'
assert_eq "$(dated 15)" "$(printf '%s' "$out" | jq -r .claude.resets.updated)" 'json ledger updated date'
assert_eq 3 "$(printf '%s' "$out" | jq -r .claude.resets.available)" 'json count unchanged'
ledger '"updated":"nope",'
assert_eq null "$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json | jq -r .claude.resets.updated)" 'json updated null when unreadable'
# Codex: live, never labelled hand-kept, same text as before.
printf '#!/bin/bash\necho "1 %s"\n' "$((NOW+864000))" > "$T/codex-resets"; chmod +x "$T/codex-resets"
printf '%s\n' '{"claude_plan":"none","codex":"pro","gemini":"none","jules":false}' > "$T/profile.json"
out=$(TZ=UTC QUOTA_CODEX_CMD=/bin/echo QUOTA_CODEX_RESETS_CMD="$T/codex-resets" bash "$ROOT/plugins/routing-kit/bin/kit-quota")
assert_eq 'Codex 5h – · wk – · 1 reset banked (next expires 28 May)' "$out" 'Codex resets text unchanged'
assert_eq live "$(TZ=UTC QUOTA_CODEX_CMD=/bin/echo QUOTA_CODEX_RESETS_CMD="$T/codex-resets" bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json | jq -r .codex.resets.source)" 'json source live'
printf '%s\n' '{"claude_plan":"max","codex":"none","gemini":"none","jules":false}' > "$T/profile.json"
# Exercise the native Gemini parser with fresh cached API replies.
export KIT_AGY_BIN="$T/missing-agy"
base=$(date +%s)
printf '%s\n' '{"claude_plan":"none","codex":"none","gemini":"pro","jules":false}' > "$T/profile.json"
reply() {
  python3 - "$T/agy-quota.json" "$1" "$2" <<'PYREPLY'
import datetime, json, sys
reset = datetime.datetime.fromtimestamp(int(sys.argv[3]), datetime.timezone.utc).isoformat()
json.dump({'command': {'data': {'groups': [{'buckets': [{'id':'gemini-5h','remaining_fraction':float(sys.argv[2]),'reset_time':reset}]}]}}}, open(sys.argv[1], 'w'))
PYREPLY
}
reply .2 "$((base+7200))"
export QUOTA_NOW=$(date +%s)
bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json >/dev/null
reply .8 "$((base+7200+120))"   # exactly at the 120 s tolerance, from the same base second (no clock race)
export QUOTA_NOW=$(date +%s)
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 80 "$(printf '%s' "$out" | jq -r .gemini.five_hour.percent)" 'replica lower reading retained at tolerance boundary'
reply .8 "$((base+7200+300))"   # well past the tolerance: a new reset
export QUOTA_NOW=$(date +%s)
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 20 "$(printf '%s' "$out" | jq -r .gemini.five_hour.percent)" 'new reset accepts lower reading'
# 14/12: every agy start signs in to Google. A failed /quota call is not retried within the TTL, and the last
# good reply keeps answering; a fresh reply is reused for the TTL too.
printf '#!/bin/bash\necho x >> "%s"\nexit 3\n' "$T/agy-calls" > "$T/agy-fail"; chmod +x "$T/agy-fail"
agy_test_status "$T/agy-fail"
export KIT_AGY_BIN="$T/agy-fail"
rm -f "$T/agy-calls" "$T/agy-quota.failed"
# 15/12 (owner): by default reading usage never starts agy.
reply .4 "$((base+7200+300))"; touch -t 202001010000 "$T/agy-quota.json"
export QUOTA_NOW=$(date +%s)
out=$(env -u KIT_AGY_QUOTA_REFRESH bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 0 "$(cat "$T/agy-calls" 2>/dev/null | wc -l | tr -d ' ')" 'by default kit-quota starts no agy'
assert_eq 60 "$(printf '%s' "$out" | jq -r .gemini.five_hour.percent)" 'by default the last reply answers'
export KIT_AGY_QUOTA_REFRESH=1   # the opt-in refresh path below
reply .4 "$((base+7200+300))"; touch -t 202001010000 "$T/agy-quota.json"
export QUOTA_NOW=$(date +%s)
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 1 "$(wc -l < "$T/agy-calls" | tr -d ' ')" 'a stale reply asks agy once'
assert_eq 60 "$(printf '%s' "$out" | jq -r .gemini.five_hour.percent)" 'a failed call keeps the last good reply'
export QUOTA_NOW=$(date +%s)   # each real run reads the clock; a clock older than the failure mark would retry
bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json >/dev/null
assert_eq 1 "$(wc -l < "$T/agy-calls" | tr -d ' ')" 'no second agy call while the failure is fresh'
rm -f "$T/agy-quota.failed"; reply .4 "$((base+7200+300))"
export QUOTA_NOW=$(date +%s)   # the reply was written now: an older clock would see it as future-dated and ask again
bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json >/dev/null
assert_eq 1 "$(wc -l < "$T/agy-calls" | tr -d ' ')" 'a fresh reply is reused instead of asking agy'
unset KIT_AGY_QUOTA_REFRESH
export KIT_AGY_BIN="$T/missing-agy"
# Native Codex session cache survives a changing source for sixty seconds.
printf '%s\n' '{"claude_plan":"none","codex":"pro","gemini":"none","jules":false}' > "$T/profile.json"
export CODEX_HOME="$T/codex"
mkdir -p "$CODEX_HOME/sessions/2026/01/01"
printf '{"rate_limits":{"primary":{"used_percent":10,"resets_at":%s,"window_minutes":300}}}\n' "$((QUOTA_NOW+7200))" > "$CODEX_HOME/sessions/2026/01/01/a.jsonl"
export QUOTA_CODEX_RESETS_CMD="$T/no-reader"
bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json >/dev/null
sed -i.bak 's/10/40/' "$CODEX_HOME/sessions/2026/01/01/a.jsonl"
export QUOTA_NOW=$(date +%s)
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 10 "$(printf '%s' "$out" | jq -r .codex.five_hour.percent)" 'native Codex cache'
export QUOTA_NOW=$((QUOTA_NOW+61))
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 40 "$(printf '%s' "$out" | jq -r .codex.five_hour.percent)" 'Codex cache expires'
export QUOTA_NOW=$(date +%s)
mkdir -p "$T/bin"
cat > "$T/bin/jules" <<'STUB'
#!/bin/bash
echo call >> "$ROUTING_KIT_HOME/calls"
printf 'ID  Name  Age  Status\n1  demo  1h ago  Completed\n'
STUB
chmod +x "$T/bin/jules"
export PATH="$T/bin:$PATH"
printf '%s\n' '{"claude_plan":"none","codex":"none","gemini":"none","jules":true}' > "$T/profile.json"
export QUOTA_NOW=$(date +%s)
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 100 "$(printf '%s' "$out" | jq -r .jules.limit)" 'Jules default daily limit'
export QUOTA_NOW=$(date +%s)
bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json >/dev/null
assert_eq 1 "$(wc -l < "$T/calls" | tr -d ' ')" 'Jules reader cached'
# Profile reset paths expand relative to the isolated HOME.
export HOME="$T"
printf '%s\n' '{"claude_plan":"max","codex":"none","gemini":"none","jules":false,"claude_resets_file":"~/r.json"}' > "$T/profile.json"
printf '{"resets":[{"type":"weekly","expires":%s}]}\n' "$((QUOTA_NOW+7200))" > "$T/r.json"
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 1 "$(printf '%s' "$out" | jq -r .claude.resets.available)" 'profile reset path expands HOME'
# Different session roots must not share a fresh native reader cache.
printf '%s\n' '{"claude_plan":"none","codex":"pro","gemini":"none","jules":false}' > "$T/profile.json"
export CODEX_HOME="$T/codex-other"
mkdir -p "$CODEX_HOME/sessions/2026/01/01"
printf '{"rate_limits":{"primary":{"used_percent":77,"resets_at":%s,"window_minutes":300}}}\n' "$((QUOTA_NOW+7200))" > "$CODEX_HOME/sessions/2026/01/01/a.jsonl"
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 77 "$(printf '%s' "$out" | jq -r .codex.five_hour.percent)" 'Codex cache separates session roots'
export CODEX_HOME="$T/codex"
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 40 "$(printf '%s' "$out" | jq -r .codex.five_hour.percent)" 'Codex original root retains reading'
# Speak the app-server protocol, recording each actual launch.
unset QUOTA_CODEX_RESETS_CMD
cat > "$T/server.py" <<'SERVER'
import json, os, sys
with open(os.path.join(os.environ['HOME'], 'server-calls'), 'a') as f:
    f.write(os.getcwd() + '\n')
for line in sys.stdin:
    msg = json.loads(line)
    if msg.get('id') == 1:
        print(json.dumps({'id': 1, 'result': {}}), flush=True)
    elif msg.get('id') == 2:
        credits = None if os.path.exists(os.path.join(os.environ['HOME'], 'null-reply')) else {'availableCount': 2, 'credits': []}
        print(json.dumps({'id': 2, 'result': {'rateLimitResetCredits': credits}}), flush=True)
SERVER
export CODEX_RESETS_CMD="python3 $T/server.py"
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json)
assert_eq 2 "$(printf '%s' "$out" | jq -r .codex.resets.available)" 'app-server reset credits'
assert_eq "$HOME" "$(cat "$T/server-calls")" 'app-server runs in HOME'
bash "$ROOT/plugins/routing-kit/bin/kit-quota" --json >/dev/null
assert_eq 1 "$(wc -l < "$T/server-calls" | tr -d ' ')" 'app-server credits cached within 600 seconds'
rm "$T/cache/codex-resets.cache"
touch "$T/null-reply"
out=$(bash "$ROOT/plugins/routing-kit/bin/kit-quota")
assert_contains "$out" 'resets ?' 'null app-server credits stay unknown'
printf 'PASS %s / FAIL %s\n' "$PASS_COUNT" "$FAIL_COUNT"
[ "$FAIL_COUNT" = 0 ]
