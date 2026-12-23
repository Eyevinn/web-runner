#!/usr/bin/env bash
# tests/test-entrypoint-ready-marker.sh
#
# Readiness marker tests for scripts/docker-entrypoint.sh
# (Eyevinn/web-runner#89, contract with osaas-deploy-manager#2632).
#
# The marker /tmp/.osc-app-ready must be absent while the loading or error page
# is served, absent between the loading server's stop and the app accepting a
# connection, present once the app accepts a connection, and removed before the
# error page is exec'd after the app exits non-zero.
#
# The real marker path and port 8080 are rewritten to sandbox values with sed
# so the tests neither touch /tmp/.osc-app-ready nor need port 8080.
#
# Usage (from the repo root): bash tests/test-entrypoint-ready-marker.sh

ENTRYPOINT="scripts/docker-entrypoint.sh"
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/uc"
REAL_NODE=$(command -v node)
[ -n "$REAL_NODE" ] || { echo "FAIL: node not found"; exit 1; }
PORT=$((20000 + RANDOM % 20000))
MARKER="$TMP/ready"
export REAL_NODE STUB_DIR="$TMP" PORT MARKER

if grep -q '^readonly OSC_RUNNER_READY_MARKER=/tmp/.osc-app-ready$' "$ENTRYPOINT"; then
  pass "marker path is /tmp/.osc-app-ready"
else
  fail "marker path is /tmp/.osc-app-ready"
fi

# App stand-in: listens after APP_DELAY ms; with APP_LIFETIME it exits with
# APP_EXIT that many ms after it started listening.
cat > "$TMP/app.js" <<'JS'
const fs = require('fs'), net = require('net');
const d = process.env.STUB_DIR;
fs.writeFileSync(d + '/app_env', `${process.env.READY_MARKER}\n${process.env.OTHER_VALUE}\n`);
fs.writeFileSync(d + '/app_started', '1');
setTimeout(() => {
  net.createServer((s) => s.end()).listen(Number(process.env.PORT), '0.0.0.0', () => {
    fs.writeFileSync(d + '/app_listening', '1');
    if (process.env.APP_LIFETIME) setTimeout(() => process.exit(Number(process.env.APP_EXIT || 0)), Number(process.env.APP_LIFETIME));
  });
}, Number(process.env.APP_DELAY || 0));
JS
cat > "$TMP/bin/node" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "/runner/loading-server.js" ]; then
  case "$*" in
    *failed*)
      echo "$*" > "$STUB_DIR/errpage_args"
      [ -e "$MARKER" ] && echo present > "$STUB_DIR/marker_at_errpage" || echo absent > "$STUB_DIR/marker_at_errpage"
      exit 0 ;;
    *) exec sleep 60 ;;
  esac
fi
exec "$REAL_NODE" "$@"
STUB
cat > "$TMP/bin/npm" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  run) [ "$BUILD_FAIL" = 1 ] && exit 1; exit 0 ;;
  install) exit 0 ;;
esac
exec "$REAL_NODE" "$STUB_DIR/app.js"
STUB
cat > "$TMP/bin/setpriv" <<'STUB'
#!/usr/bin/env bash
shift 3
exec "$@"
STUB
cat > "$TMP/bin/getent" <<'STUB'
#!/usr/bin/env bash
echo "node:x:1000:1000:Linux User,,,:/home/node:/bin/ash"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/chown"
# Configuration service stand-in: prints what the test put in the file.
printf '#!/usr/bin/env bash\ncat "%s"\n' "$TMP/config" > "$TMP/bin/osc"
cat > "$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '{"code":"refresh_token_invalid"}\n401\n'
STUB
# The server started after the app exits does not get the test's variables, so
# write them into the node stub.
sed -i -e "2i STUB_DIR='$TMP'" -e "2i MARKER='$MARKER'" "$TMP/bin/node"
chmod +x "$TMP"/bin/*

# Final block (app start to exit) with the signal-handling helpers.
hstart=$(grep -n '^# BEGIN signal-handling' "$ENTRYPOINT" | head -1 | cut -d: -f1)
hend=$(grep -n '^# END signal-handling' "$ENTRYPOINT" | head -1 | cut -d: -f1)
fstart=$(grep -n '^RUN_ARGS=' "$ENTRYPOINT" | head -1 | cut -d: -f1)
if [ -z "$hstart" ] || [ -z "$hend" ] || [ -z "$fstart" ]; then
  echo "FAIL: could not locate helpers / final block in $ENTRYPOINT"
  exit 1
fi
{
  echo '#!/bin/bash'
  sed -n "${hstart},${hend}p" "$ENTRYPOINT"
  echo 'trap on_term TERM INT'
  echo 'PM_NAME="${PM_NAME:-npm}"'
  echo "OSC_RUNNER_READY_MARKER=$MARKER"
  sed -n "${fstart},\$p" "$ENTRYPOINT"
} | sed "s#/dev/tcp/127.0.0.1/8080#/dev/tcp/127.0.0.1/$PORT#; s#/dev/tcp/localhost/8080#/dev/tcp/localhost/$PORT#" > "$TMP/final.sh"
grep -q "/dev/tcp/127.0.0.1/$PORT" "$TMP/final.sh" || { echo "FAIL: probe port not rewritten"; exit 1; }

# Whole entrypoint with its paths pointed at the sandbox. Refuses to run if a
# literal source directory path survives the rewrite.
sed -e "s#/usercontent#$TMP/uc#g; s#/usr/local/bin/osc#$TMP/bin/osc#g; s#/tmp/.osc-app-ready#$MARKER#g; s#/dev/tcp/127.0.0.1/8080#/dev/tcp/127.0.0.1/$PORT#; s#/dev/tcp/localhost/8080#/dev/tcp/localhost/$PORT#" "$ENTRYPOINT" > "$TMP/entry.sh"
if grep -q '/usercontent' "$TMP/entry.sh"; then
  echo "FAIL: source directory path was not rewritten"
  exit 1
fi
echo '{"scripts":{"build":"x"}}' > "$TMP/uc/package.json"

ORIG_PATH="$PATH"
clean() { rm -f "$TMP"/{app_env,own,target,config,app_started,app_listening,errpage_args,marker_at_errpage,seen_present,seen_present_early} "$MARKER"; }

# Records whether the marker is ever present, and whether it was present
# before the app listened (a violation).
watch_marker() {
  (
    while true; do
      if [ -e "$MARKER" ]; then
        touch "$TMP/seen_present"
        [ -e "$TMP/app_listening" ] || touch "$TMP/seen_present_early"
      fi
      sleep 0.05
    done
  ) &
  WATCH_PID=$!
}
stop_watch() { kill "$WATCH_PID" 2>/dev/null; wait "$WATCH_PID" 2>/dev/null; }

# ---- 1: passing path. Absent until the app listens, present afterwards.
clean
export PATH="$TMP/bin:$ORIG_PATH"
APP_DELAY=1500 bash "$TMP/final.sh" npm start > "$TMP/out" 2>&1 &
EP=$!
watch_marker
for _ in $(seq 1 100); do [ -e "$TMP/app_started" ] && break; sleep 0.1; done
if [ ! -e "$MARKER" ] && [ ! -e "$TMP/app_listening" ]; then
  pass "1a marker absent after app start, before it listens"
else
  fail "1a marker present (or app already listening) before the check"
fi
for _ in $(seq 1 100); do [ -e "$MARKER" ] && break; sleep 0.1; done
sleep 0.2
if [ -e "$MARKER" ] && [ -e "$TMP/app_listening" ]; then
  pass "1b marker present once the app accepts a connection"
else
  fail "1b marker=$([ -e "$MARKER" ] && echo yes || echo no) listening=$([ -e "$TMP/app_listening" ] && echo yes || echo no)"
fi
[ ! -e "$TMP/seen_present_early" ] && pass "1c marker never seen before the app listened" || fail "1c marker seen before the app listened"
kill -TERM "$EP"
wait "$EP"
stop_watch
[ ! -e "$MARKER" ] && pass "1d marker removed after the app stopped" || fail "1d marker left behind after shutdown"
export PATH="$ORIG_PATH"

# ---- 2: app exits non-zero after it started: marker gone before the error page.
clean
export PATH="$TMP/bin:$ORIG_PATH"
watch_marker
APP_DELAY=300 APP_LIFETIME=1500 APP_EXIT=3 bash "$TMP/final.sh" npm start > "$TMP/out" 2>&1
RC=$?
stop_watch
export PATH="$ORIG_PATH"
if [ -e "$TMP/seen_present" ]; then pass "2a marker was present while the app was up"; else fail "2a marker never appeared"; fi
if [ "$(cat "$TMP/errpage_args" 2>/dev/null)" = "/runner/loading-server.js error-page.html failed" ] && [ "$(cat "$TMP/marker_at_errpage" 2>/dev/null)" = "absent" ]; then
  pass "2b app exit 3 after start: error page exec'd with the marker already removed"
else
  fail "2b errpage='$(cat "$TMP/errpage_args" 2>/dev/null)' marker_at_errpage='$(cat "$TMP/marker_at_errpage" 2>/dev/null)' rc=$RC"
fi

# ---- 3: failing build: marker never present, a stale one is removed at start.
clean
export PATH="$TMP/bin:$ORIG_PATH"
touch "$MARKER"
watch_marker
env -u CONFIG_SVC -u CONFIG_API_KEY -u GIT_URL -u GITHUB_URL SOURCE_URL="s3://bucket/not-a-zip.txt" BUILD_FAIL=1 timeout 30 bash "$TMP/entry.sh" npm start > "$TMP/out" 2>&1
RC=$?
sleep 0.2
stop_watch
export PATH="$ORIG_PATH"
if [ "$(cat "$TMP/errpage_args" 2>/dev/null)" = "/runner/loading-server.js error-page.html failed" ] && [ "$(cat "$TMP/marker_at_errpage" 2>/dev/null)" = "absent" ] && [ ! -e "$MARKER" ] && [ ! -e "$TMP/app_started" ]; then
  pass "3 failing build: error page served, app never started, marker absent (stale one removed)"
else
  fail "3 failing build: errpage='$(cat "$TMP/errpage_args" 2>/dev/null)' marker_at_errpage='$(cat "$TMP/marker_at_errpage" 2>/dev/null)' app_started=$([ -e "$TMP/app_started" ] && echo yes || echo no) rc=$RC"
  sed 's/^/  | /' "$TMP/out" | head -15
fi

# Start the whole entrypoint in the background: [extra env assignments]
start_entry() {
  env -u CONFIG_SVC -u CONFIG_API_KEY -u GIT_URL -u GITHUB_URL -u GIT_TOKEN \
    SOURCE_URL="s3://bucket/not-a-zip.txt" "$@" \
    timeout 30 bash "$TMP/entry.sh" npm start > "$TMP/out" 2>&1 &
  EP=$!
}
wait_for_file() { local i; for i in $(seq 1 100); do [ -e "$1" ] && return 0; sleep 0.1; done; return 1; }
wait_for_accept() { local i; for i in $(seq 1 100); do grep -q "accepts connections" "$TMP/out" && return 0; sleep 0.1; done; return 1; }

# ---- 4: configured values named like the marker variable do not move it.
clean
export PATH="$TMP/bin:$ORIG_PATH"
echo keep > "$TMP/own"
cat > "$TMP/config" <<CONFIG
export READY_MARKER="$TMP/own"
export OSC_RUNNER_READY_MARKER="$TMP/own"
export OTHER_VALUE="other"
CONFIG
start_entry CONFIG_SVC=cfg OSC_ACCESS_TOKEN=x
wait_for_accept
[ -f "$MARKER" ] && pass "4a configured name: marker is at the runner's path" || fail "4a configured name: no marker at the runner's path"
[ "$(cat "$TMP/own" 2>/dev/null)" = keep ] && pass "4b configured file unchanged while the app runs" || fail "4b configured file changed while the app runs"
[ "$(cat "$TMP/app_env" 2>/dev/null)" = "$TMP/own
other" ] && pass "4c app receives its configured values" || fail "4c app environment: $(cat "$TMP/app_env" 2>/dev/null)"
kill -TERM "$EP"
wait "$EP"
[ "$(cat "$TMP/own" 2>/dev/null)" = keep ] && [ ! -e "$MARKER" ] && pass "4d after stop: configured file unchanged, marker removed" || fail "4d after stop"
export PATH="$ORIG_PATH"

# ---- 5: a link at the marker path is replaced, never written through.
for kind in existing dangling; do
  clean
  export PATH="$TMP/bin:$ORIG_PATH"
  [ "$kind" = existing ] && echo keep > "$TMP/target"
  start_entry APP_DELAY=1500
  wait_for_file "$TMP/app_started"
  ln -s "$TMP/target" "$MARKER"
  wait_for_accept
  if [ "$kind" = existing ]; then
    [ "$(cat "$TMP/target" 2>/dev/null)" = keep ] && pass "5 $kind link: target unchanged" || fail "5 $kind link: target changed"
  else
    [ ! -e "$TMP/target" ] && pass "5 $kind link: target not created" || fail "5 $kind link: target created"
  fi
  [ -f "$MARKER" ] && [ ! -L "$MARKER" ] && pass "5 $kind link: marker is a regular file" || fail "5 $kind link: marker is not a regular file"
  kill -TERM "$EP"
  wait "$EP"
  export PATH="$ORIG_PATH"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
