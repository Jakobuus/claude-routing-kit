# Opt-in diagnostics for Gemini tests. Keep output even when a caller discards it.
GEMINI_BUILD="$RK_TEST_ROOT/tests/gemini-build-evidence"
export RK_GEMINI_EVIDENCE
RK_GEMINI_EVIDENCE=$(mktmp)
gemini_dump_evidence() {
  /usr/bin/python3 -B "$RK_TEST_ROOT/tests/gemini_evidence.py" "$_MKTMP_LIST" "$RK_GEMINI_EVIDENCE" >&2
}
fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "FAIL: $1" >&2
  gemini_dump_evidence
}
_gemini_evidence_exit() {
  local code=$?
  if [ "$code" -ne 0 ] || [ "$FAIL_COUNT" -ne 0 ]; then gemini_dump_evidence; fi
  _mktmp_cleanup
  return "$code"
}
trap _gemini_evidence_exit EXIT
