#!/usr/bin/env bash
# tests/test-entrypoint-clone-retry.sh
#
# Behavioural tests for clone_with_retry in scripts/docker-entrypoint.sh.
# The real helper is extracted from the entrypoint and run with stub `git`,
# `sleep` and `node` on PATH.
#
# Usage: bash tests/test-entrypoint-clone-retry.sh

ENTRYPOINT="scripts/docker-entrypoint.sh"
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

hstart=$(grep -n '^# BEGIN signal-handling' "$ENTRYPOINT" | head -1 | cut -d: -f1)
hend=$(grep -n '^# END signal-handling' "$ENTRYPOINT" | head -1 | cut -d: -f1)
cstart=$(grep -n '# BEGIN clone-retry' "$ENTRYPOINT" | head -1 | cut -d: -f1)
cend=$(grep -n '# END clone-retry' "$ENTRYPOINT" | head -1 | cut -d: -f1)
if [ -z "$hstart" ] || [ -z "$hend" ] || [ -z "$cstart" ] || [ -z "$cend" ]; then
  echo "FAIL: could not locate helpers in $ENTRYPOINT"
  exit 1
fi
{
  sed -n "${hstart},${hend}p" "$ENTRYPOINT"
  echo 'git_scrub_stderr() { "$@" 2> >(sed -r "s/gh[pso]_[A-Za-z0-9]{20,}/[REDACTED]/g" >&2); }'
  sed -n "${cstart},${cend}p" "$ENTRYPOINT"
} > "$TMP/block.sh"


# git stub: STUB_MODE is "ok", "always:<message>" or "fail<N>:<message>"
# (fail N times with the message, then succeed).
cat > "$TMP/bin/git" <<'STUB'
#!/usr/bin/env bash
n=$(cat "$STUB_DIR/git_calls" 2>/dev/null || echo 0)
n=$((n + 1)); echo "$n" > "$STUB_DIR/git_calls"
case "$STUB_MODE" in
  ok) exit 0 ;;
  always:*) echo "${STUB_MODE#always:}" >&2; exit 128 ;;
  fail*:*)
    count="${STUB_MODE#fail}"; count="${count%%:*}"
    if [ "$n" -le "$count" ]; then echo "${STUB_MODE#*:}" >&2; exit 128; fi
    exit 0 ;;
esac
STUB
cat > "$TMP/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$1" >> "$STUB_DIR/sleeps"
exit 0
STUB
chmod +x "$TMP"/bin/*

# run_block <mode>; sets OUT, RC, GIT_CALLS, LONG_SLEEPS (sleeps > 1s)
run_block() {
  rm -f "$TMP/git_calls" "$TMP/sleeps"
  OUT=$(STUB_MODE="$1" STUB_DIR="$TMP" PATH="$TMP/bin:$PATH" GIT_HOST_PUBLIC="git.example" GIT_PATH="/o/r.git" \
    bash -c 'GIT_AUTH_ARGS=(-c "http.extraheader=AUTHORIZATION: basic c2VjcmV0"); rm() { :; }; . "'"$TMP"'/block.sh"; clone_with_retry; echo "RC=$?"' 2>&1)
  RC=$(echo "$OUT" | sed -n 's/^RC=//p')
  GIT_CALLS=$(cat "$TMP/git_calls" 2>/dev/null || echo 0)
  LONG_SLEEPS=0
  [ -f "$TMP/sleeps" ] && LONG_SLEEPS=$(grep -vc '^1$' "$TMP/sleeps")
}

# Passing path: first attempt succeeds, nothing slept
run_block ok
[ "$RC" = "0" ] && [ "$GIT_CALLS" = "1" ] && [ ! -f "$TMP/sleeps" ] && pass "first attempt ok -> 1 call, no sleep" || fail "first attempt ok (rc=$RC calls=$GIT_CALLS)"

# Transient failure then success: continues
run_block "fail2:fatal: unable to access: The requested URL returned error: 503"
[ "$RC" = "0" ] && [ "$GIT_CALLS" = "3" ] && pass "503 twice then ok -> success on attempt 3" || fail "transient then ok (rc=$RC calls=$GIT_CALLS)"
[ "$LONG_SLEEPS" = "2" ] && pass "two backoff waits" || fail "expected 2 backoff waits, got $LONG_SLEEPS"

# Transient failure forever: bounded, fails
run_block "always:fatal: unable to access: The requested URL returned error: 503"
[ "$RC" = "1" ] && [ "$GIT_CALLS" = "7" ] && pass "persistent 503 -> 7 attempts then failure" || fail "persistent 503 (rc=$RC calls=$GIT_CALLS)"
echo "$OUT" | grep -q "clone failed after 7 attempt" && pass "exhaustion logged" || fail "exhaustion not logged"

# Permanent errors: single attempt, no backoff
for msg in "fatal: Authentication failed for 'https://git.example/o/r.git/'" "fatal: repository 'https://git.example/o/r.git/' not found" "remote: HTTP 403 forbidden" "fatal: could not read Username"; do
  run_block "always:$msg"
  [ "$RC" = "1" ] && [ "$GIT_CALLS" = "1" ] && [ "$LONG_SLEEPS" = "0" ] && pass "permanent ('${msg:0:30}') -> 1 attempt, no wait" || fail "permanent '$msg' (rc=$RC calls=$GIT_CALLS waits=$LONG_SLEEPS)"
done

# Credentials never in output
run_block "always:fatal: boom ghp_abcdefghijklmnopqrstuvwxyz0123 returned error: 503"
echo "$OUT" | grep -q "ghp_abcdefghij" && fail "token leaked" || pass "token redacted across attempts"
echo "$OUT" | grep -q "c2VjcmV0" && fail "auth header leaked" || pass "auth header not in output"

# Entrypoint wiring: failure goes to the failed state, never on to npm install
grep -q 'if ! clone_with_retry; then' "$ENTRYPOINT" && pass "caller checks clone result" || fail "caller does not check clone result"
awk '/if ! clone_with_retry; then/{f=1} f&&/exec node \/runner\/loading-server.js error-page.html failed/{print "yes"; exit}' "$ENTRYPOINT" | grep -q yes && pass "failure execs failed page" || fail "failure does not exec failed page"

echo "Passed: $PASS, Failed: $FAIL"
[ "$FAIL" -eq 0 ]
