#!/bin/bash
# Independent part 1 of codex_build; every original case runs once.
. "$(dirname "$0")/cases/codex_build_setup.sh"

# --- dirty repo -> 2 ---
src=$(mk_src_repo)
echo more >> "$src/a.txt"
brief=$(mk_brief)
home=$(mktmp)
argv_log=$(mktmp)/argv.log
fakebin=$(mk_fake_codex_bin "$argv_log")
assert_exit 2 "dirty repo refused" -- env PATH="$fakebin:$PATH" ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name myrun --brief "$brief"

# --- codex missing -> 3, with an install hint ---
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
emptybin=$(mktmp)
out=$(env PATH="$emptybin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name myrun --brief "$brief" 2>&1)
code=$?
assert_eq 3 "$code" "missing codex exits 3"
assert_contains "$out" "codex login" "missing-codex message mentions login"

# --- successful run: fake codex gets the model and full-access flag;
# diff and run dir are printed; ledger gets one line. --------------------
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
argv_log=$(mktmp)/argv.log
: > "$argv_log"
fakebin=$(mk_fake_codex_bin "$argv_log")
out=$(env PATH="$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name myrun --brief "$brief")
code=$?
assert_eq 0 "$code" "successful codex build exits 0"
assert_contains "$out" "hello.txt" "diff shows the new file"
assert_contains "$out" "run dir:" "run dir is printed"

assert_eq worker "$(cat "$argv_log.role")" "Codex worker role"
argv=$(cat "$argv_log")
assert_contains "$argv" "-m $(/usr/bin/jq -r .codex.build "$(dirname "$BIN")/../rules/models.json")" "fake codex received the default build model from models.json"
assert_contains "$argv" "--dangerously-bypass-approvals-and-sandbox" "fake codex received the full-access flag"
case " $argv " in
  *" -s "*|*" --sandbox "*|*" --sandbox="*|*"workspace-write"*)
    fail "sandbox option reached codex" ;;
  *) pass ;;
esac

ledger="$home/ledger.tsv"
if [ -f "$ledger" ]; then
  lines=$(grep -c $'\tcodex\t' "$ledger")
  assert_eq 1 "$lines" "ledger has exactly one codex line"
else
  fail "ledger.tsv was not created"
fi

# --- explicit --model overrides the default ---
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
argv_log=$(mktmp)/argv.log
: > "$argv_log"
fakebin=$(mk_fake_codex_bin "$argv_log")
env PATH="$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name myrun --brief "$brief" --model gpt-6-luna >/dev/null
assert_contains "$(cat "$argv_log")" "-m gpt-6-luna" "explicit --model is passed through"

# Reintroducing credential scans must fail these acceptance cases.
for access_case in repo brief env-name; do
  src=$(mk_src_repo)
  brief=$(mk_brief)
  key="sk-""ant-api03-$(printf 'A%.0s' {1..24})"
  case "$access_case" in
    repo)
      printf 'API_KEY=%s\n' "$key" > "$src/.env.example"
      git -C "$src" add .env.example
      git -C "$src" commit -qm 'add example configuration' ;;
    brief) printf 'key: %s\n' "$key" >> "$brief" ;;
    env-name)
      brief="$(mktmp)/.env"
      printf 'create hello.txt containing hi\n' > "$brief" ;;
  esac
  home=$(mktmp)
  argv_log="$(mktmp)/argv.log"
  fakebin=$(mk_fake_codex_bin "$argv_log")
  env PATH="$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" \
    "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name "access-$access_case" --brief "$brief" >/dev/null 2>&1
  assert_eq 0 "$?" "$access_case: Codex starts with the caller's access"
  [ -s "$argv_log" ] && pass || fail "$access_case: Codex was not started"
  run_dir=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
  [ -s "$run_dir/build.patch" ] && grep -q hello.txt "$run_dir/build.patch" && pass || fail "$access_case: no build patch"
  [ -z "$(find "$home" -name 'secret-scan*.txt')" ] && pass || fail "$access_case: scan report written"
  assert_eq 1 "$(grep -c $'\tcodex\t' "$home/ledger.tsv")" "$access_case: one ledger line"
  assert_eq 0 "$(tail -1 "$home/ledger.tsv" | cut -f7)" "$access_case: successful ledger exit"
done

# --- P1: on a clean run, the run dir still holds a brief snapshot whose
# content matches the original exactly -- that snapshot, not a fresh
# re-read of the original, is what Codex receives. Uses its
# own $snap_home so it cannot be confused with the acceptance cases above.
src=$(mk_src_repo)
brief=$(mk_brief)
snap_home=$(mktmp)
fakebin=$(mk_fake_codex_bin "$(mktmp)/argv.log")
env PATH="$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$snap_home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name snaprun --brief "$brief" >/dev/null 2>&1
run_dir=$(find "$snap_home/runs" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1)
if [ -n "$run_dir" ] && [ -f "$run_dir/brief.md" ] && diff -q "$brief" "$run_dir/brief.md" >/dev/null 2>&1; then
  pass
else
  fail "no matching brief snapshot was left in the run dir for a clean run"
fi

# --- re-review2 P1: codex must receive the frozen snapshot bytes, not a
# live read of the original brief. A fake codex tampers the original brief
# file (as another process might, in the gap between the snapshot being
# taken and codex being launched) before reading its own stdin, then
# records exactly what it received. If the script fed codex "$BRIEF"
# directly instead of the snapshot, codex's own tamper write -- landing in
# the same file its stdin is reading from -- would show up in the capture. -
src=$(mk_src_repo)
d=$(mktmp)
printf 'ORIGINAL-MARKER\n' > "$d/brief.md"
toctou_home=$(mktmp)
stdin_capture=$(mktmp)/codex-stdin.txt
fakebin=$(mk_fake_codex_bin_toctou "$stdin_capture" "$d/brief.md" 'TAMPERED-MARKER
')
env PATH="$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$toctou_home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name toctourun --brief "$d/brief.md" >/dev/null 2>&1
if [ -f "$stdin_capture" ] && grep -q "ORIGINAL-MARKER" "$stdin_capture" \
  && ! grep -q "TAMPERED-MARKER" "$stdin_capture"; then
  pass
else
  fail "codex must receive the frozen snapshot, not a live re-read of a tampered original brief"
fi

# --- finding 4: missing-codex (an early preflight failure) also logs one
# ledger line. ----------------------------------------------------------------
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
emptybin=$(mktmp)
env PATH="$emptybin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name myrun --brief "$brief" >/dev/null 2>&1
if [ -f "$home/ledger.tsv" ]; then
  lines=$(grep -c $'\tcodex\t' "$home/ledger.tsv")
  assert_eq 1 "$lines" "missing-codex preflight failure still writes exactly one ledger line"
else
  fail "ledger.tsv was not created for the missing-codex failure"
fi

# --- an unsafe tree after codex succeeds must not report success ---
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
fakebin=$(mk_fake_codex_bin_breaks_git)
out=$(env PATH="$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name gitfailrun --brief "$brief" 2>&1)
code=$?
run_dir=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1)
[ -n "$run_dir" ] && chmod -R 755 "$run_dir/wt/.git" "$run_dir/git.pristine" 2>/dev/null
if [ "$code" -ne 0 ]; then
  pass
else
  fail "a git add/diff failure after codex succeeded must not exit 0"
fi
assert_eq 4 "$code" "a git failure after codex succeeded exits 4"
# ... and the exported tree and pristine .git (even with 000 modes) are deleted anyway.
if [ -n "$run_dir" ] && [ ! -e "$run_dir/wt" ] && [ ! -e "$run_dir/git.pristine" ]; then
  pass
else
  fail "the repo copy was not deleted after a git failure"
fi

# --- finding 5: a --name or --model with a tab/newline/CR is refused before
# anything is logged, so it can never forge extra ledger rows or columns. -----
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
bad_name=$'job\nforged\trow'
assert_exit 2 "a --name with an embedded newline/tab is refused" -- env ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name "$bad_name" --brief "$brief"
if [ -f "$home/ledger.tsv" ]; then
  fail "a rejected --name must never reach the ledger"
else
  pass
fi

home=$(mktmp)
assert_exit 2 "a --model with an embedded tab is refused" -- env ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name okname --brief "$brief" --model $'bad\tmodel'
if [ -f "$home/ledger.tsv" ]; then
  fail "a rejected --model must never reach the ledger"
else
  pass
fi

# --- re-review P2: a ledger write failure (KIT_HOME can't be created) must
# never mask the real exit code. The trap has to isolate ledger_append's
# own kit_die/exit, or a failed ledger write for a missing-codex run would
# be reported as exit 2 instead of 3. -------------------------------------
src=$(mk_src_repo)
brief=$(mk_brief)
emptybin=$(mktmp)
badhome="/dev/null/rk-review-$$"
out=$(env PATH="$emptybin:/usr/bin:/bin" ROUTING_KIT_HOME="$badhome" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name myrun --brief "$brief" 2>&1)
code=$?
assert_eq 3 "$code" "a ledger write failure must not mask the real (missing-codex) exit code"
assert_contains "$out" "codex login" "the missing-codex message still comes through"

# Captured terminal stderr from codex-cli 0.166.0 on 2026-12-02, with an empty,
# mode-0700 CODEX_HOME in `kit-scratch new b1-auth-probe` (git init first):
# CODEX_HOME=<dir> codex exec -m gpt-6-luna "hi" </dev/null
# Keep the real error as a fixture; the request metadata is from that capture.
authbin=$(mktmp)
cat > "$authbin/not-logged-in.stderr" <<'EOF'
ERROR: unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses, cf-ray: a63d3ac5bf9bd009-SJC, request id: req_949dc17a266f4452bd3bca28d2eab3e3
EOF
cat > "$authbin/codex" <<'EOF'
#!/bin/bash
cat "$(dirname "$0")/not-logged-in.stderr" >&2
exit 1
EOF
chmod +x "$authbin/codex"
brief=$(mk_brief)
out=$(env PATH="$authbin:/usr/bin:/bin" ROUTING_KIT_HOME="$(mktmp)" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name auth --brief "$brief" 2>&1); code=$?
assert_eq 3 "$code" "Codex login failure exits 3"
assert_contains "$out" "Codex is not logged in; run codex login" "Codex login failure gives command"

# Reading login phrases (even the real error) in a tool result must not diagnose
# a provider failure as a login failure. Codex prints tool transcripts on stderr.
cat > "$authbin/codex" <<'EOF'
#!/bin/bash
cat >/dev/null
printf '%s\n' 'exec' 'cat kit-codex-build succeeded in 1ms:' >&2
printf '%s\n' 'not logged in|please log in|authentication required|unauthorized|run codex login' >&2
cat "$(dirname "$0")/not-logged-in.stderr" >&2
printf '%s\n' 'remaining file contents' 'ERROR: provider overloaded' >&2
exit 1
EOF
out=$(env PATH="$authbin:/usr/bin:/bin" ROUTING_KIT_HOME="$(mktmp)" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name quoted-auth --brief "$brief" 2>&1); code=$?
assert_eq 4 "$code" "login phrases inside a tool result exit 4"
assert_contains "$out" "codex exec failed" "quoted login phrases report provider failure"

# A terminated provider takes priority over any login-looking text, and its
# partial edits still survive in a patch. This kills the stand-in by a real signal.
cat > "$authbin/codex" <<'EOF'
#!/bin/bash
cat >/dev/null
while [ "$#" -gt 0 ]; do
  if [ "$1" = -C ]; then shift; printf 'partial work\n' > "$1/partial.txt"; fi
  shift
done
cat "$(dirname "$0")/not-logged-in.stderr" >&2
kill -TERM "$$"
EOF
home=$(mktmp)
out=$(env PATH="$authbin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name stopped --brief "$brief" 2>&1); code=$?
assert_eq 4 "$code" "SIGTERM to Codex exits 4"
assert_contains "$out" "codex exec was stopped by signal 15" "SIGTERM reports the signal"
assert_contains "$out" "its partial edits are in" "SIGTERM reports salvaged edits"
run_dir=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)
if [ -s "$run_dir/build.patch" ] && grep -q '+partial work' "$run_dir/build.patch"; then
  pass
else
  fail "SIGTERM preserves partial edits in build.patch"
fi
# Apply the salvage against real git, not a stand-in.
assert_exit 0 "SIGTERM salvage applies to the source base" -- git -C "$src" apply --check "$run_dir/build.patch"

printf '#!/bin/bash\necho "provider overloaded"\nexit 1\n' > "$authbin/codex"
assert_exit 4 "Codex provider failure exits 4" -- env PATH="$authbin:/usr/bin:/bin" ROUTING_KIT_HOME="$(mktmp)" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name provider --brief "$brief"

# --- Linux (and WSL2, which reports uname as Linux) is a supported system
# now: a faked Linux uname must run the whole build normally, not refuse
# the way it used to when the kit was macOS-only. --------------------------
fakeuname=$(mktmp)
cat > "$fakeuname/uname" <<'EOF'
#!/bin/bash
echo "Linux"
EOF
chmod +x "$fakeuname/uname"
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
fakebin=$(mk_fake_codex_bin "$(mktmp)/argv.log")
assert_exit 0 "codex build runs on a faked Linux uname" -- env PATH="$fakeuname:$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name linuxrun --brief "$brief"

# Native Windows (no WSL) is not supported: a MINGW64_NT-shaped uname
# refuses with the supported-systems message.
winbin=$(mktmp)
cat > "$winbin/uname" <<'EOF'
#!/bin/bash
echo "MINGW64_NT-10.0"
EOF
chmod +x "$winbin/uname"
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
out=$(env PATH="$winbin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name winrun --brief "$brief" 2>&1)
code=$?
assert_eq 2 "$code" "codex build refuses on a faked native-Windows uname"
assert_contains "$out" "routing-kit needs macOS, Linux, or WSL2 on Windows" "codex build prints the supported-systems message on native Windows"

# --- a missing jq exits 3 with an install hint, not a masked "invalid
# models file" (exit 2) -- KIT_TEST_NO_JQ forces "not found" the way a
# genuinely jq-less host would resolve, since this dev Mac always has
# /usr/bin/jq for real. -------------------------------------------------
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
fakebin=$(mk_fake_codex_bin "$(mktmp)/argv.log")
out=$(env KIT_TEST_NO_JQ=1 PATH="$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name nojqrun --brief "$brief" 2>&1)
code=$?
assert_eq 3 "$code" "codex build exits 3 when jq is missing"
assert_contains "$out" "install jq" "codex build gives the install-jq hint, not a generic models-file error"

# --- a missing python3 exits 3 with an install hint. -----------------
src=$(mk_src_repo)
brief=$(mk_brief)
home=$(mktmp)
fakebin=$(mk_fake_codex_bin "$(mktmp)/argv.log")
out=$(env KIT_TEST_NO_PYTHON3=1 PATH="$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" \
  "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$src" --name nopy3run --brief "$brief" 2>&1)
code=$?
assert_eq 3 "$code" "codex build exits 3 when python3 is missing"
assert_contains "$out" "install python3" "codex build gives the install-python3 hint, without a misleading downstream error"


echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
