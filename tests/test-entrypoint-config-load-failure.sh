#!/usr/bin/env bash
# tests/test-entrypoint-config-load-failure.sh
#
# Behavioural tests for the CONFIG_SVC load block of scripts/docker-entrypoint.sh.
# The real block is extracted from the entrypoint and run with stub `osc`,
# `timeout`, `sleep` and `node` on PATH.
#
# Expected: timeout, non-zero exit and garbled stdout enter the loading-server
# failed state (exec node ... failed); success and an empty store continue.
#
# Usage: bash tests/test-entrypoint-config-load-failure.sh

ENTRYPOINT="scripts/docker-entrypoint.sh"
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

# Extract the real config block
start=$(grep -n '^LOADED_CONFIG_EXPORTS=""' "$ENTRYPOINT" | head -1 | cut -d: -f1)
end=$(grep -n '^if \[\[ -z "\$APP_URL" \]\]' "$ENTRYPOINT" | head -1 | cut -d: -f1)
if [ -z "$start" ] || [ -z "$end" ]; then
  echo "FAIL: could not locate config block in $ENTRYPOINT"
  exit 1
fi
# The block runs its long steps through run_cancellable (signal-handling
# helpers at the top of the entrypoint), so include those definitions.
hstart=$(grep -n '^# BEGIN signal-handling' "$ENTRYPOINT" | head -1 | cut -d: -f1)
hend=$(grep -n '^# END signal-handling' "$ENTRYPOINT" | head -1 | cut -d: -f1)
if [ -z "$hstart" ] || [ -z "$hend" ]; then
  echo "FAIL: could not locate signal-handling helpers in $ENTRYPOINT"
  exit 1
fi
{ sed -n "${hstart},${hend}p" "$ENTRYPOINT"; sed -n "${start},$((end - 1))p" "$ENTRYPOINT"; } > "$TMP/block.sh.orig"
# The entrypoint calls the CLI by absolute path; point it at the stub.
sed "s#/usr/local/bin/osc#$TMP/bin/osc#g" "$TMP/block.sh.orig" > "$TMP/block.sh"
grep -q "$TMP/bin/osc" "$TMP/block.sh" || { echo "FAIL: CLI call not found in config block"; exit 1; }

cat > "$TMP/bin/timeout" <<'STUB'
#!/usr/bin/env bash
[ "$STUB_MODE" = "timeout" ] && { echo "x" >> "$STUB_DIR/cli_calls"; exit 124; }
shift
exec "$@"
STUB
cat > "$TMP/bin/osc" <<'STUB'
#!/usr/bin/env bash
echo "x" >> "$STUB_DIR/cli_calls"
case "$STUB_MODE" in
  ok) echo "export FOO='bar'"; echo "export BAZ='1'" ;;
  empty) ;;
  garbled) echo "something unexpected" ;;
  fail) echo "boom" >&2; exit 1 ;;
  leakfail) echo "export SECRET='s3cr3t-value'"; echo "boom" >&2; exit 1 ;;
  leaktimeout) echo "export SECRET='s3cr3t-value'"; exit 124 ;;
  leakgarbled) echo "export 1BAD=s3cr3t-value" ;;
  sigterm) echo "x" >&2; kill -TERM $$ ;;
  npmsigterm) echo "npm error signal SIGTERM" >&2; exit 1 ;;
  expired) echo "Authorization token expired" >&2; exit 1 ;;
esac
STUB
cat > "$TMP/bin/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat > "$TMP/bin/node" <<'STUB'
#!/usr/bin/env bash
echo "$*" > "$STUB_DIR/node_args"
STUB
chmod +x "$TMP"/bin/*

# run_block <mode> [token] [config_svc]; sets OUT, CLI_CALLS, NODE_ARGS
run_block() {
  rm -f "$TMP/cli_calls" "$TMP/node_args"
  OUT=$(STUB_MODE="$1" STUB_DIR="$TMP" PATH="$TMP/bin:$PATH" OSAAS_CLI_VERSION=0.0.0 OSC_ACCESS_TOKEN="${2-tok}" CONFIG_SVC="${3-mystore}" \
    bash -c 'LOADING_PID=999999; . "'"$TMP"'/block.sh"; echo "CONTINUED FOO=$FOO"' 2>&1)
  CLI_CALLS=0
  [ -f "$TMP/cli_calls" ] && CLI_CALLS=$(wc -l < "$TMP/cli_calls" | tr -d ' ')
  NODE_ARGS=$(cat "$TMP/node_args" 2>/dev/null)
}

# The stub node returns after recording the exec args; "CONTINUED" is still
# printed by the wrapper then, so failure is detected via NODE_ARGS instead.
FAILED_ARGS="/runner/loading-server.js error-page.html failed"

for mode in timeout sigterm npmsigterm fail garbled; do
  run_block "$mode"
  [ "$NODE_ARGS" = "$FAILED_ARGS" ] && pass "$mode -> failed state" || fail "$mode -> failed state (args='$NODE_ARGS')"
  [ "$CLI_CALLS" = "3" ] && pass "$mode -> 3 attempts" || fail "$mode -> expected 3 attempts, got $CLI_CALLS"
  echo "$OUT" | grep -q "\[CONFIG\] ERROR: Failed to load config" && pass "$mode -> ERROR line logged" || fail "$mode -> ERROR line missing"
done

run_block expired
[ "$NODE_ARGS" = "$FAILED_ARGS" ] && pass "expired -> failed state" || fail "expired -> failed state"
[ "$CLI_CALLS" = "1" ] && pass "expired -> no retry" || fail "expired -> expected 1 attempt, got $CLI_CALLS"
echo "$OUT" | grep -q "refresh-app-config" && pass "expired -> refresh-app-config hint kept" || fail "expired -> hint missing"

# Secret redaction: stdout (decrypted export lines) must never reach the logs
for mode in leakfail leaktimeout leakgarbled; do
  run_block "$mode"
  [ "$NODE_ARGS" = "$FAILED_ARGS" ] && pass "$mode -> failed state unchanged" || fail "$mode -> failed state (args='$NODE_ARGS')"
  echo "$OUT" | grep -q "s3cr3t-value" && fail "$mode -> secret leaked to logs" || pass "$mode -> secret not in logs"
  echo "$OUT" | grep -q "\[CONFIG\] ERROR: Failed to load config" && pass "$mode -> ERROR line logged" || fail "$mode -> ERROR line missing"
done
run_block leakfail
echo "$OUT" | grep -q "boom" && pass "stderr diagnostic still logged" || fail "stderr diagnostic missing"

# Passing paths
run_block ok
if echo "$OUT" | grep -q "CONTINUED FOO=bar" && [ -z "$NODE_ARGS" ]; then
  pass "success -> continues with env vars loaded"
else
  fail "success -> continues (out='$OUT')"
fi

run_block empty
if echo "$OUT" | grep -q "CONTINUED" && [ -z "$NODE_ARGS" ] && echo "$OUT" | grep -q "has no parameters"; then
  pass "empty store -> continues (not a failure)"
else
  fail "empty store -> continues (out='$OUT')"
fi

run_block fail tok ""
if [ "$CLI_CALLS" = "0" ] && [ -z "$NODE_ARGS" ]; then
  pass "no CONFIG_SVC -> block skipped"
else
  fail "no CONFIG_SVC -> block skipped"
fi

run_block fail "" mystore
if [ "$CLI_CALLS" = "0" ] && [ -z "$NODE_ARGS" ]; then
  pass "no OSC_ACCESS_TOKEN -> block skipped (unchanged)"
else
  fail "no OSC_ACCESS_TOKEN -> block skipped"
fi

# A CLI killed by SIGTERM is reported as a timeout
for mode in sigterm npmsigterm; do
  run_block "$mode"
  echo "$OUT" | grep -q "config-to-env timed out after 60s" && pass "$mode -> timeout reason" || fail "$mode -> timeout reason missing"
done

# The CLI comes from the image: no npx and no @latest in the entrypoint or any Dockerfile
if grep -n 'npx\|@latest' "$ENTRYPOINT" Dockerfile* | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' | grep -q .; then
  fail "npx or @latest still referenced in entrypoint/Dockerfile"
else
  pass "no npx and no @latest in entrypoint/Dockerfile"
fi
for df in Dockerfile*; do
  grep -q 'npm install --global.*"@osaas/cli@${OSAAS_CLI_VERSION}"' "$df" && pass "$df installs the CLI from OSAAS_CLI_VERSION" || fail "$df does not install the CLI from OSAAS_CLI_VERSION"
  [ "$(grep -c '^ENV OSAAS_CLI_VERSION=' "$df")" = "1" ] && pass "$df pins the version once" || fail "$df must pin the version exactly once"
done

# The install RUN must remove the npm cache in the same layer (a cached tarball
# under /root/.npm/_cacache fails the maker secret scan and the image is not published)
for df in Dockerfile*; do
  install_run=$(sed -e ':a' -e '/\\$/N; s/\\\n//; ta' "$df" | grep '^RUN .*npm install --global')
  if echo "$install_run" | grep -q 'npm cache clean --force' && echo "$install_run" | grep -q 'rm -rf /root/\.npm'; then
    pass "$df install RUN removes the npm cache"
  else
    fail "$df install RUN must run 'npm cache clean --force && rm -rf /root/.npm' in the same layer"
  fi
done

echo "Passed: $PASS, Failed: $FAIL"
[ "$FAIL" -eq 0 ]
