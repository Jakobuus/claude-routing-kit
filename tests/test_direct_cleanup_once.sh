#!/bin/bash
. "$(dirname "$0")/lib.sh"
. "$RK_TEST_ROOT/tests/agy-auth.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
t=$(mktmp); src=$t/repo; mkdir "$src" "$t/bin"
git -C "$src" init -q
printf 'old\n' > "$src/a"
git -C "$src" add a
git -C "$src" -c user.name=Test -c user.email=t@t commit -qm base
printf 'edit a\n' > "$t/brief"
cat > "$t/bin/codex" <<'STUB'
#!/bin/bash
cat >/dev/null
while [ "$#" -gt 0 ]; do
 if [ "$1" = -C ]; then shift; cd "$1" || exit 1; fi
 shift
done
echo new > a
STUB
cat > "$t/bin/agy" <<'STUB'
#!/bin/bash
echo new > a
printf '{"status":"SUCCESS","response":"done"}\n'
STUB
cat > "$t/bin/lsof" <<'STUB'
#!/bin/bash
echo check >> "$P9_CHECK_LOG"
if [ "${P9_BUSY:-}" = yes ]; then
 printf 'COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nsleep 424242 user cwd DIR 1,1 0 42 /held\n'
 exit 0
fi
exit 1
STUB
chmod +x "$t/bin/"*
agy_test_status "$t/bin/agy" build
for provider in codex gemini; do
 for busy in no yes real; do
  test_home=$(mktmp); log=$test_home/checks
  if [ "$busy" = real ]; then test_path="$t/bin:/usr/bin:/bin"; mv "$t/bin/lsof" "$t/lsof"; else test_path="$t/bin:/usr/bin:/bin"; fi
  out=$(env PATH="$test_path" ROUTING_KIT_HOME="$test_home" P9_CHECK_LOG="$log" P9_BUSY="$busy" KIT_AGY_BIN="$t/bin/agy" \
    "$ROOT/tests/with-timeout" 120 "$ROOT/plugins/routing-kit/bin/kit-$provider-build" --repo "$src" --name once --brief "$t/brief" 2>&1)
  rc=$?
  assert_eq 0 "$rc" "$provider $busy build succeeds"
  if [ "$busy" = real ]; then
    mv "$t/lsof" "$t/bin/lsof"
    assert_eq 0 "$(find "$test_home/runs" -type d -name wt | wc -l | tr -d ' ')" "$provider real lsof settles"
  else
    # Settle checks before moving and again while aside; a busy first look stops.
    checks=2; [ "$busy" != yes ] || checks=1
    assert_eq "$checks" "$(wc -l < "$log" | tr -d ' ')" "$provider $busy only settle process checks"
    if [ "$busy" = yes ]; then
      note=$(find "$test_home/retained" -name '*.why' -type f | head -1)
      assert_contains "$(cat "$note")" 'pid 424242' "$provider busy reason retained"
    fi
  fi
 done
done
echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
